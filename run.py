#!/usr/bin/env python3
import collections
import json
import os
import socket
import struct
import subprocess
import time

import tornado.ioloop
import tornado.web
import tornado.httpserver
import tornado.websocket
import tornado.wsgi

from app import create_app
from app.routes._utils import get_wifi_ip
from app.services import get_control_service, record_ws_connect, record_ws_disconnect, record_ws_joystick
from src.state import get_state_collector

app = create_app()
wsgi_container = tornado.wsgi.WSGIContainer(app)


class MJPEGStreamHandler(tornado.web.RequestHandler):
    """Tornado 原生异步 handler，不阻塞 IOLoop"""

    async def get(self):
        collector = get_state_collector()

        if collector._camera is None:
            from app.services.camera_service import CameraService
            service = CameraService.get_instance()
            service._ensure_camera()

        if collector._camera is None or not hasattr(collector._camera, "_frame_ready"):
            self.set_status(500)
            self.write({"error": "camera not available"})
            return

        # 采集分辨率在打开摄像头时固定（320x180），推流不再逐连接重开 UVC：
        # 反复 close/reopen 会与采集线程读帧竞争，并可能拖死 UVC/CMA。
        fps = int(self.get_argument("fps", "24"))
        interval = 1.0 / max(1, min(fps, 24))

        self.set_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
        self.set_header("Access-Control-Allow-Origin", "*")
        self.set_header("Cache-Control", "no-cache, no-store, must-revalidate")
        self.set_header("Pragma", "no-cache")
        self.set_header("Expires", "0")

        # ── TCP optimizations ──────────────────────────────────────
        stream = self.request.connection.stream
        stream.set_nodelay(True)
        sock = stream.socket
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 256 * 1024)
        has_cork = hasattr(socket, "TCP_CORK")

        io_loop = tornado.ioloop.IOLoop.current()

        while collector._running:
            jpg_bytes = await io_loop.run_in_executor(
                None, self._read_and_encode, collector
            )
            if jpg_bytes is None:
                await tornado.gen.sleep(0.05)
                continue

            # Frame skip: don't push if last flush hasn't completed
            if stream.writing():
                await tornado.gen.sleep(0.01)
                continue

            # Single write (merge header + jpeg + footer → one send())
            frame_data = (
                b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\n\r\n"
                % len(jpg_bytes)
                + jpg_bytes
                + b"\r\n"
            )

            try:
                if has_cork:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_CORK, 1)
                self.write(frame_data)
                await self.flush()
            except (tornado.iostream.StreamClosedError, OSError):
                break
            finally:
                if has_cork:
                    try:
                        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_CORK, 0)
                    except OSError:
                        # 客户端已断开时 fd 已失效，忽略即可
                        pass

            await tornado.gen.sleep(interval)

    @staticmethod
    def _read_and_encode(collector):
        """在 thread pool 中执行 camera read + JPEG 编码"""
        import cv2  # 延迟导入，避免拖慢启动

        if collector._camera is None:
            return None
        ret, frame = collector._camera.read()
        if not ret or frame is None:
            return None
        # skip frames older than 2s (camera may have stalled)
        frame_age = time.monotonic() - collector._camera._frame_ts
        if frame_age > 2.0:
            return None
        ret, jpg = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, 40])
        if not ret:
            return None
        return jpg.tobytes()


class ControlWebSocket(tornado.websocket.WebSocketHandler):
    def check_origin(self, origin):
        return True

    def open(self):
        # 非关键逻辑全部隔离：任何异常都不能导致连接被关闭
        self._status_timer = None
        self._last_left = 0
        self._last_right = 0
        self._status_ticks = 0
        try:
            self.set_nodelay(True)
            self._status_timer = tornado.ioloop.PeriodicCallback(
                self._push_status, 200
            )
            self._status_timer.start()
        except Exception as e:
            print(f"[ws] 状态推送启动失败（不影响控制）: {e}")

        ip = None
        try:
            ip = get_wifi_ip()
        except Exception as e:
            print(f"[ws] 获取本机 IP 失败，跳过欢迎帧: {e}")

        try:
            clients = record_ws_connect()
            print(f"[ws] 控制通道已连接: {self.request.remote_ip} (clients={clients})")
        except Exception as e:
            print(f"[ws] 连接计数失败: {e}")

        if ip:
            self._send_json({"type": "ip", "ip": ip})

    async def on_message(self, message):
        if not isinstance(message, bytes) or len(message) < 2:
            return
        if len(message) < 3:
            return
        # 摇杆: [0xAA, x, y]
        if message[0] == 0xAA:
            from app.services.status_reporter import log_command
            x = message[1] if message[1] < 128 else message[1] - 256
            y = message[2] if message[2] < 128 else message[2] - 256
            log_command({"type": "joystick", "x": x, "y": y})
            try:
                record_ws_joystick(x, y)
            except Exception as e:
                print(f"[ws] 摇杆状态记录失败: {e}")
            left = max(-60, min(60, y + x))
            right = max(-60, min(60, y - x))
            # 外设故障时静默忽略，避免每条摇杆帧都抛异常
            try:
                await tornado.ioloop.IOLoop.current().run_in_executor(
                    None, get_control_service().run_motor, left, right
                )
            except Exception:
                pass
            return
        # JSON 命令: [0xDD, json_bytes...]
        if message[0] == 0xDD:
            try:
                cmd = json.loads(message[1:].decode("utf-8"))
            except (json.JSONDecodeError, UnicodeDecodeError):
                return
            await self._handle_json(cmd)

    async def _handle_json(self, cmd: dict):
        typ = cmd.get("type", "")
        service = get_control_service()

        if typ == "action":
            try:
                result = await tornado.ioloop.IOLoop.current().run_in_executor(
                    None,
                    service.execute_action,
                    cmd.get("action", "stop"),
                    cmd.get("speed", 50),
                    cmd.get("time", 0),
                )
            except Exception as e:
                result = {"status": "error", "message": str(e)}
            self._send_json({"type": "action", "result": result})

        elif typ == "raw_command":
            try:
                result = await tornado.ioloop.IOLoop.current().run_in_executor(
                    None, service.send_raw_command, cmd.get("cmd", "")
                )
            except Exception as e:
                result = {"status": "error", "message": str(e)}
            self._send_json({"type": "raw_command", "result": result})

        elif typ == "ip":
            try:
                ip = get_wifi_ip()
            except Exception as e:
                print(f"[ws] 获取本机 IP 失败: {e}")
                ip = "unknown"
            self._send_json({"type": "ip", "ip": ip})

        elif typ == "reinitialize":
            try:
                result = await tornado.ioloop.IOLoop.current().run_in_executor(
                    None, service.reinitialize_motor_pair
                )
            except Exception as e:
                result = {"status": "error", "message": str(e)}
            self._send_json({"type": "reinitialize", "result": result})

    def on_close(self):
        if self._status_timer is not None:
            self._status_timer.stop()
        try:
            clients = record_ws_disconnect()
            print(f"[ws] 控制通道已断开 (clients={clients})")
        except Exception as e:
            print(f"[ws] 断开计数失败: {e}")
        tornado.ioloop.IOLoop.current().add_callback(
            self._stop_motor_async
        )

    async def _stop_motor_async(self):
        try:
            await tornado.ioloop.IOLoop.current().run_in_executor(
                None, get_control_service().run_motor, 0, 0
            )
        except Exception:
            pass

    def _send_json(self, data: dict):
        try:
            self.write_message(b"\xDD" + json.dumps(data).encode("utf-8"), binary=True)
        except tornado.websocket.WebSocketClosedError:
            pass

    def _push_status(self):
        collector = get_state_collector()
        left = int(collector._status.left_speed * 1000)
        right = int(collector._status.right_speed * 1000)
        self._status_ticks += 1
        if (left == self._last_left and right == self._last_right
                and self._status_ticks < 10):
            return
        self._status_ticks = 0
        self._last_left = left
        self._last_right = right
        buf = struct.pack("<Bhh", 0xBB, left, right)
        try:
            self.write_message(buf, binary=True)
        except tornado.websocket.WebSocketClosedError:
            pass


def make_app():
    return tornado.web.Application(
        [
            (r"/api/camera/stream", MJPEGStreamHandler),
            (r"/ws/control", ControlWebSocket),
            (r".*", tornado.web.FallbackHandler, dict(fallback=wsgi_container)),
        ]
    )


def ensure_cert(cert_path, key_path):
    """Generate self-signed certificate if not present."""
    if os.path.exists(cert_path) and os.path.exists(key_path):
        return True
    try:
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                key_path,
                "-out",
                cert_path,
                "-days",
                "3650",
                "-nodes",
                "-subj",
                "/CN=AKA-00",
            ],
            check=True,
            capture_output=True,
        )
        print(f"Self-signed cert generated: {cert_path}")
        return True
    except Exception as e:
        print(f"Failed to generate self-signed cert: {e}")
        return False


if __name__ == "__main__":
    tornado_app = make_app()

    # HTTP
    http_port = int(os.getenv("APP_HTTP_PORT", "80"))
    tornado.httpserver.HTTPServer(tornado_app).listen(http_port)
    print(f"HTTP listening on port {http_port}")

    # HTTPS
    project_dir = os.path.dirname(os.path.abspath(__file__))
    cert_path = os.getenv("APP_CERT_PATH", os.path.join(project_dir, "cert.pem"))
    key_path = os.getenv("APP_KEY_PATH", os.path.join(project_dir, "key.pem"))
    if ensure_cert(cert_path, key_path):
        https_port = int(os.getenv("APP_HTTPS_PORT", "443"))
        tornado.httpserver.HTTPServer(
            tornado_app,
            ssl_options={
                "certfile": cert_path,
                "keyfile": key_path,
            },
        ).listen(https_port)
        print(f"HTTPS listening on port {https_port}")

    print(f"WebSocket 控制端点: ws://<ip>:{http_port}/ws/control")
    print(f"WS 状态观测: GET http://<ip>:{http_port}/api/system/info (字段 ws)")

    tornado.ioloop.IOLoop.current().start()
