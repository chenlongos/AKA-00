"""OpenCV 摄像头驱动"""
import threading
import time

_cv2 = None  # 延迟导入 OpenCV，首次打开摄像头才加载（省启动时间）


def _ensure_cv2():
    """延迟导入 cv2：成功返回模块，失败返回 None"""
    global _cv2
    if _cv2 is None:
        try:
            import cv2
            _cv2 = cv2
        except ImportError:
            _cv2 = False
    return _cv2 if _cv2 else None


class Camera:
    """
    OpenCV 摄像头驱动。

    使用单例模式 + 独立采集线程，只保留最新帧。
    """

    _instance: "Camera | None" = None
    _lock = threading.Lock()

    def __init__(self, device: int = 0, width: int = 640, height: int = 480, fps: int = 15):
        self._cap = None
        self._device = device
        self._width = width
        self._height = height
        self._fps = fps
        self._frame = None
        self._frame_ts = 0.0
        self._frame_lock = threading.Lock()
        self._cap_lock = threading.Lock()
        self._frame_ready = threading.Event()
        self._running = False
        self._thread: threading.Thread | None = None

    @classmethod
    def get_instance(cls, device: int = 0, width: int = 640, height: int = 480, fps: int = 15) -> "Camera":
        """获取 Camera 单例"""
        if cls._instance is None:
            with cls._lock:
                if cls._instance is None:
                    cls._instance = Camera(device, width, height, fps)
                    if not cls._instance._open():
                        raise RuntimeError(f"Failed to open camera device {device}")
                    cls._instance._start_capture()
        return cls._instance

    def _apply_format(self, target_w: int, target_h: int, cv2) -> tuple[int, int]:
        """对已打开的 VideoCapture 设置 MJPG + 分辨率 + 帧率，并回读实际值。

        V4L2 驱动对 set() 的返回值不可靠（可能静默失败），必须用 get() 回读。
        返回 (实际宽度, 实际高度)。
        """
        self._cap.set(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*"MJPG"))
        self._cap.set(cv2.CAP_PROP_FRAME_WIDTH, target_w)
        self._cap.set(cv2.CAP_PROP_FRAME_HEIGHT, target_h)
        self._cap.set(cv2.CAP_PROP_FPS, self._fps)
        actual_w = int(self._cap.get(cv2.CAP_PROP_FRAME_WIDTH))
        actual_h = int(self._cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
        if actual_w != target_w or actual_h != target_h:
            import sys
            print(
                f"[Camera] 分辨率未生效: 请求 {target_w}x{target_h}  实际 {actual_w}x{actual_h}",
                file=sys.stderr, flush=True,
            )
        return actual_w, actual_h

    def _open(self) -> bool:
        """打开摄像头，设置 MJPG 格式 + 分辨率 + 帧率，回读实际分辨率。"""
        cv2 = _ensure_cv2()
        if cv2 is None:
            return False
        self._cap = cv2.VideoCapture(self._device)
        if not self._cap.isOpened():
            self._cap = None
            return False
        actual_w, actual_h = self._apply_format(self._width, self._height, cv2)
        self._width, self._height = actual_w, actual_h
        return True

    def set_resolution(self, width: int, height: int) -> bool:
        """切换采集分辨率：重开设备 + 设置 MJPG + 回读实际值。

        V4L2 驱动的 set() 可能静默失败，必须回读 get() 验证；不匹配时
        打印警告并以实际值更新内部状态，保证后续编码用正确的帧尺寸。
        """
        cv2 = _ensure_cv2()
        if width == self._width and height == self._height and self._cap is not None and self._cap.isOpened():
            return True
        if cv2 is None:
            return False
        with self._cap_lock:
            if self._cap is not None:
                self._cap.release()
            self._cap = cv2.VideoCapture(self._device)
            ok = False
            if self._cap.isOpened():
                actual_w, actual_h = self._apply_format(width, height, cv2)
                self._width, self._height = actual_w, actual_h
                ok = True
            else:
                self._cap = None
            with self._frame_lock:
                self._frame = None
            self._frame_ready.clear()
            return ok

    def _start_capture(self):
        """启动采集线程"""
        if self._running:
            return
        self._running = True
        self._thread = threading.Thread(target=self._capture_loop, daemon=True)
        self._thread.start()

    def _capture_loop(self):
        """独立采集线程，只保留最新帧"""
        interval = 1.0 / max(1, self._fps)
        while self._running:
            loop_start = time.monotonic()
            # 在 _cap_lock 内读，避免与 set_resolution 重开设备竞态
            with self._cap_lock:
                if self._cap is None or not self._cap.isOpened():
                    ret, frame = False, None
                else:
                    ret, frame = self._cap.read()
            if not ret or frame is None:
                time.sleep(0.01)
                continue
            with self._frame_lock:
                self._frame = frame.copy()
                self._frame_ts = time.monotonic()
            self._frame_ready.set()
            elapsed = time.monotonic() - loop_start
            if elapsed < interval:
                time.sleep(interval - elapsed)

    def is_available(self) -> bool:
        """检查摄像头是否可用"""
        return self._cap is not None and self._cap.isOpened()

    def read(self):
        """读取最新帧（不拷贝，直接返回引用）"""
        with self._frame_lock:
            if self._frame is None:
                return False, None
            return True, self._frame

    def release(self):
        """释放摄像头资源"""
        self._running = False
        if self._thread is not None:
            self._thread.join(timeout=1)
            self._thread = None
        with self._cap_lock:
            with self._frame_lock:
                self._frame = None
            if self._cap is not None:
                self._cap.release()
                self._cap = None

    @classmethod
    def reset(cls):
        """重置单例"""
        with cls._lock:
            if cls._instance is not None:
                cls._instance.release()
            cls._instance = None
