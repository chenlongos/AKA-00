import threading
import time

from src.arm_control.interfaces import create_gripper
from src.base_control.interfaces import create_motor_pair
from src.state import get_state_collector

_WHEEL_CIRCUMFERENCE_M = 3.1415926535 * 0.062  # 轮径 62mm


class HardwareReleasedError(RuntimeError):
    """硬件已让渡给外部程序（demo）时调用控制接口抛出。"""


class HardwareUnavailableError(RuntimeError):
    """外设初始化失败（如 ESP32-C3 无响应）导致硬件不可用时抛出。"""


class ControlService:
    def __init__(self, config):
        self._config = config
        self._arm_driver = config.arm_driver
        self._duration_timer: threading.Timer | None = None
        self._duration_timer_lock = threading.Lock()
        self._arm_lock = threading.Lock()
        self._hardware_lock = threading.Lock()
        self._hardware_released = False
        # 外设故障不应阻止服务启动：初始化失败时降级为 None，
        # 控制类调用抛出 HardwareUnavailableError，可通过 reinitialize 重连。
        try:
            self._motor_pair = self._create_motor_pair()
        except Exception as e:
            print(f"[control] 底盘初始化失败，电机控制暂不可用（其余服务正常启动）: {e}")
            self._motor_pair = None
        try:
            self._gripper = self._create_gripper()
        except Exception as e:
            print(f"[control] 夹爪初始化失败，机械臂控制暂不可用（其余服务正常启动）: {e}")
            self._gripper = None

    def _create_motor_pair(self):
        motor_pair = create_motor_pair(
            port=self._config.base_port,
            backend=self._config.base_driver,
        )
        get_state_collector().set_motor_pair(motor_pair)
        return motor_pair

    def _create_gripper(self):
        return create_gripper(
            driver=self._config.arm_driver,
            port=self._config.arm_port,
            baudrate=self._config.arm_baudrate,
        )

    @property
    def hardware_released(self) -> bool:
        return self._hardware_released

    def release_hardware(self, reason: str = "") -> dict[str, object]:
        """关闭底盘/机械臂串口和摄像头，把硬件让渡给外部程序（如 demo）。

        电机必须先发停转指令再关串口：ESP32 断连后会保持最后一条 PWM 指令。
        幂等，重复调用无副作用。
        """
        with self._hardware_lock:
            if self._hardware_released:
                return {"status": "already_released", "reason": reason}
            self._cancel_pending_stop()
            try:
                self._motor_pair.sleep()
            except Exception:
                pass
            try:
                self._motor_pair.close()
            except Exception:
                pass
            with self._arm_lock:
                try:
                    self._gripper.disconnect()
                except Exception:
                    pass
            get_state_collector().set_motor_pair(None)
            get_state_collector().set_target_speed(0, 0)
            try:
                from app.services.camera_service import CameraService

                CameraService.get_instance().close()
            except Exception:
                pass
            self._hardware_released = True
            return {"status": "released", "reason": reason}

    def acquire_hardware(self) -> dict[str, object]:
        """重新接管底盘/机械臂串口（demo 退出后调用）。幂等。

        重新创建驱动对象并重新加载 arm_angles.json（demo 运行期间 Web 界面
        可能更新过角度）。
        """
        with self._hardware_lock:
            if not self._hardware_released:
                return {"status": "already_acquired"}
            errors = []
            try:
                self._motor_pair = self._create_motor_pair()
            except Exception as e:
                self._motor_pair = None
                errors.append(f"motor: {e}")
            try:
                self._gripper = self._create_gripper()
            except Exception as e:
                self._gripper = None
                errors.append(f"gripper: {e}")
            self._hardware_released = False
            if errors:
                return {"status": "partial", "errors": errors}
            return {"status": "acquired"}

    def _ensure_hardware(self) -> None:
        if self._hardware_released:
            raise HardwareReleasedError(
                "hardware released to external program (demo running), "
                "stop the demo first"
            )

    def _require_motor(self) -> None:
        if self._motor_pair is None:
            raise HardwareUnavailableError(
                "底盘（ESP32-C3）未连接或初始化失败，请检查 UART 后发送 reinitialize 重连"
            )

    def _require_gripper(self) -> None:
        if self._gripper is None:
            raise HardwareUnavailableError(
                "夹爪未连接或初始化失败，请检查串口连接后重启服务重连"
            )

    def hardware_status(self) -> dict[str, bool]:
        """外设可用性，供 /api/system/info 展示。"""
        return {
            "motor": self._motor_pair is not None,
            "gripper": self._gripper is not None,
        }

    def execute_action(self, action: str, speed: int = 50, milliseconds: float = 0) -> dict:
        # speed: 电机百分比 (1~100)，默认 50
        self._ensure_hardware()
        self._cancel_pending_stop()
        if not (self._apply_base_action(action, speed) or self._apply_arm_action(action)):
            raise ValueError(f"unsupported action: {action}")

        if milliseconds > 0 and action in ["up", "down", "left", "right"]:
            self._schedule_stop(milliseconds / 1000.0)
            return {"status": "success", "message": f"{action} scheduled for {milliseconds}ms"}

        return {"status": "success", "action": action}

    def run_motor(self, left: int, right: int, duration: float = 0) -> dict[str, int | str]:
        """设置电机速度，可选持续时间

        Args:
            left: 左轮速度 (-100 ~ 100)
            right: 右轮速度 (-100 ~ 100)
            duration: 持续时间（秒），0 表示无限
        """
        self._ensure_hardware()
        self._require_motor()
        self._cancel_pending_stop()
        self._motor_pair.set_speed(left, right)
        get_state_collector().set_target_speed(left, right)
        if duration > 0:
            self._schedule_stop(duration)
            return {"status": "success", "left": left, "right": right, "duration": duration, "mode": "scheduled"}
        return {"status": "success", "left": left, "right": right}

    def move_distance(self, direction: str, value: float, speed: int) -> dict:
        """ESP32 MCU 内部执行距离/转向控制（闭环 PID）。

        协议 CMD_MOVE_DISTANCE (0x23) 载荷: dir(1) speed(1) target(4B 大端)
          dir=0 前进 / dir=1 后退：value = 距离 (mm)
          dir=2 左转 / dir=3 右转（原地）：value = 角度 (°)
        固件内部用轮径 62mm、轴距 160mm、PPR 4680 自行换算成编码器计数，
        因此这里直接发送 mm / 度，不再做任何换算（否则会被固件二次换算）。
        """
        self._ensure_hardware()
        self._require_motor()
        import struct
        speed = min(100, max(1, abs(speed)))
        dir_map = {"forward": 0, "backward": 1, "left": 2, "right": 3}

        if direction not in dir_map:
            raise ValueError(f"unknown direction: {direction}")

        d = dir_map[direction]
        if d in (0, 1):
            target = int(round(value))       # 直行：mm
            unit = "mm"
        else:
            target = int(round(value * 10))  # 转向：0.1°（如 90° → 900）
            unit = "deg"

        if target <= 0:
            return {"status": "error", "message": "target must be positive"}

        try:
            payload = struct.pack(">BBi", d, speed, target)
            self._motor_pair._send_cmd_noresp(0x23, payload)
        except Exception:
            return {"status": "error", "message": "CMD_MOVE_DISTANCE failed"}

        return {"status": "started", "mode": "esp32", "target": value, "unit": unit}

    def send_raw_command(self, cmd: str) -> dict[str, str]:
        if self._hardware_released:
            return {"status": "error", "message": "hardware released (demo running)"}
        raw_sender = getattr(getattr(self._gripper, "_zp10s", None), "_send_raw_cmd", None)
        if cmd and raw_sender is not None:
            raw_sender(cmd)
        return {"status": "success", "cmd": cmd}

    def update_arm_angles(self, driver: str, angles: dict[str, int]) -> dict[str, object]:
        if driver != self._arm_driver:
            raise ValueError(f"driver mismatch: expected {self._arm_driver}, got {driver}")
        self._require_gripper()
        updater = getattr(self._gripper, "update_angles", None)
        if updater is not None:
            updater(angles)
        return {"status": "success", "driver": driver, "angles": angles}

    def preview_arm_angle(self, driver: str, key: str, angle: int) -> dict[str, object]:
        self._ensure_hardware()
        if driver != self._arm_driver:
            raise ValueError(f"driver mismatch: expected {self._arm_driver}, got {driver}")
        self._require_gripper()
        previewer = getattr(self._gripper, "preview_angle", None)
        if previewer is None:
            raise ValueError("current gripper does not support angle preview")
        previewer(key, angle)
        return {"status": "success", "driver": driver, "key": key, "angle": angle}

    def reinitialize_motor_pair(self) -> dict[str, object]:
        """重新初始化电机底盘（用于 tt_pid 等需要重置 ESP32 状态的场景）。

        若启动时 ESP32 无响应导致底盘不可用，此调用会尝试重新初始化连接。
        """
        self._ensure_hardware()
        if self._motor_pair is None:
            with self._hardware_lock:
                if self._motor_pair is None:
                    try:
                        self._motor_pair = self._create_motor_pair()
                        return {"status": "success", "reinitialize": "reconnected"}
                    except Exception as e:
                        return {"status": "error", "message": f"reconnect failed: {e}"}
        reinit = getattr(self._motor_pair, "reinitialize", None)
        if reinit is not None:
            result = reinit()
            return {"status": "success", "reinitialize": result}
        return {"status": "success", "reinitialize": "not_supported"}

    def _cancel_pending_stop(self) -> None:
        with self._duration_timer_lock:
            if self._duration_timer is not None:
                self._duration_timer.cancel()
                self._duration_timer = None

    def _schedule_stop(self, duration: float) -> None:
        timer = threading.Timer(duration, self._stop_motors)
        timer.daemon = True
        with self._duration_timer_lock:
            if self._duration_timer is not None:
                self._duration_timer.cancel()
            self._duration_timer = timer
        timer.start()

    def _stop_motors(self) -> None:
        try:
            self._motor_pair.sleep()
        except Exception:
            pass
        with self._duration_timer_lock:
            self._duration_timer = None

    def _apply_base_action(self, action: str, speed: int) -> bool:
        if action == "up":
            self._require_motor()
            self._motor_pair.set_speed(speed, speed)
            get_state_collector().set_target_speed(speed, speed)
        elif action == "down":
            self._require_motor()
            self._motor_pair.set_speed(-speed, -speed)
            get_state_collector().set_target_speed(-speed, -speed)
        elif action == "left":
            self._require_motor()
            self._motor_pair.set_speed(-speed, speed)
            get_state_collector().set_target_speed(-speed, speed)
        elif action == "right":
            self._require_motor()
            self._motor_pair.set_speed(speed, -speed)
            get_state_collector().set_target_speed(speed, -speed)
        elif action == "stop":
            if self._motor_pair is not None:
                self._motor_pair.brake()
            get_state_collector().set_target_speed(0, 0)
        else:
            return False
        return True

    def _apply_arm_action(self, action: str) -> bool:
        collector = get_state_collector()
        if action == "grab":
            self._require_gripper()
            collector.set_gripper_target(1)
            collector.set_gripper_status("closed")
            threading.Thread(target=self._do_grab, daemon=True).start()
        elif action == "release":
            self._require_gripper()
            threading.Thread(target=self._do_release, daemon=True).start()
        else:
            return False
        return True

    def _do_grab(self):
        if self._hardware_released:
            return
        with self._arm_lock:
            self._gripper.close()
        get_state_collector().set_gripper_target(0)

    def _do_release(self):
        if self._hardware_released:
            return
        with self._arm_lock:
            self._gripper.open()
