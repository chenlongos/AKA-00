import time

from app.config import config
from .control_service import ControlService

_control_service: ControlService | None = None

# WebSocket 控制通道状态（供 /api/system/info 观测“没连上”还是“连上未执行”）
_ws_stats = {
    "clients": 0,
    "last_connect_ts": 0.0,
    "last_disconnect_ts": 0.0,
    "last_joystick_ts": 0.0,
    "last_joystick_x": 0,
    "last_joystick_y": 0,
}


def record_ws_connect() -> int:
    _ws_stats["clients"] += 1
    _ws_stats["last_connect_ts"] = time.time()
    return _ws_stats["clients"]


def record_ws_disconnect() -> int:
    _ws_stats["clients"] = max(0, _ws_stats["clients"] - 1)
    _ws_stats["last_disconnect_ts"] = time.time()
    return _ws_stats["clients"]


def record_ws_joystick(x: int, y: int) -> None:
    _ws_stats["last_joystick_ts"] = time.time()
    _ws_stats["last_joystick_x"] = x
    _ws_stats["last_joystick_y"] = y


def get_ws_status() -> dict:
    now = time.time()
    last_joystick = _ws_stats["last_joystick_ts"]
    return {
        "clients": _ws_stats["clients"],
        "connected": _ws_stats["clients"] > 0,
        "last_connect_ts": int(_ws_stats["last_connect_ts"]) or None,
        "last_disconnect_ts": int(_ws_stats["last_disconnect_ts"]) or None,
        "last_joystick_ts": int(last_joystick) or None,
        "last_joystick_age_s": round(now - last_joystick, 1) if last_joystick else None,
        "last_joystick": {"x": _ws_stats["last_joystick_x"], "y": _ws_stats["last_joystick_y"]},
    }


def init_control_service(app) -> None:
    service = ControlService(config)
    app.extensions["control_service"] = service
    global _control_service
    _control_service = service


def set_control_service(service: ControlService) -> None:
    global _control_service
    _control_service = service


def get_control_service() -> ControlService:
    if _control_service is None:
        raise RuntimeError("ControlService not initialized")
    return _control_service


__all__ = [
    "ControlService",
    "get_control_service",
    "set_control_service",
    "init_control_service",
    "record_ws_connect",
    "record_ws_disconnect",
    "record_ws_joystick",
    "get_ws_status",
]
