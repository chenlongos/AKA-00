// 系统
export const system = {
    ip: () => fetch("/api/system/ip").then(r => r.json()),
    heartbeat: () => fetch("/api/system/heartbeat").then(r => r.json()),
};

// 电机
export const motor = {
    status: (timestamp?: number) => fetch(`/api/motor/status?timestamp=${timestamp ?? Date.now()}`).then(r => r.json()),
    direct: (left: number, right: number, duration: number = 0) =>
        fetch(`/api/motor/direct?left=${left}&right=${right}&duration=${duration}`).then(r => r.json()),
    // speed: 电机百分比 (1~100, 默认 50)
    action: (action: string, speed: number = 50, time: number = 0) =>
        fetch(`/api/control?action=${action}&speed=${speed}&time=${time}`).then(r => r.text()),
    rawCommand: (cmd: string) => fetch(`/api/motor/raw_command?cmd=${encodeURIComponent(cmd)}`).then(r => r.json()),
};

// 机械臂
export const arm = {
    angles: () => fetch("/api/arm/angles").then(r => r.json()),
    saveAngles: (driver: string, angles: object) =>
        fetch("/api/arm/angles", {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({driver, angles}),
        }).then(r => r.json()),
    defaultAngles: () => fetch("/api/arm/angles/default").then(r => r.json()),
    saveDefaultAngles: (driver: string, angles: object) =>
        fetch("/api/arm/angles/default", {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({driver, angles}),
        }).then(r => r.json()),
    preview: (driver: string, key: string, value: number, angles: object) =>
        fetch("/api/arm/angles/preview", {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({driver, key, value, angles}),
        }).then(r => r.json()),
};


// 摄像头
export const camera = {
    status: () => fetch("/api/camera/status").then(r => r.json()),
    open: () => fetch("/api/camera/open", {method: "POST"}).then(r => r.json()),
    close: () => fetch("/api/camera/close", {method: "POST"}).then(r => r.json()),
};

// 配置
export const config = {
    speed: () => fetch("/api/config/speed").then(r => r.json()),
    saveSpeed: (forward_speed: number, turn_speed: number) =>
        fetch("/api/config/speed", {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({forward_speed, turn_speed}),
        }).then(r => r.json()),
};

// Demo
export const demo = {
    list: () => fetch("/api/demo/list").then(r => r.json()),
    init: (name: string) => fetch("/api/demo/init", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({name}),
    }).then(r => r.json()),
    stop: () => fetch("/api/demo/stop", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({}),
    }).then(r => r.json()),
};

export const api = { system, motor, arm, camera, demo };

export type MotorStatus = { left: number; right: number };

export type JsonMsg =
    | { type: "ip"; ip: string }
    | { type: "action"; result: unknown }
    | { type: "raw_command"; result: unknown }
    | { type: "reinitialize"; result: unknown };

// WebSocket 实时控制通道
export class ControlSocket {
    private ws: WebSocket | null = null;
    private reconnectTimer: number | null = null;
    private onStatusChange: ((connected: boolean) => void) | null = null;
    private onMotorStatus: ((status: MotorStatus) => void) | null = null;
    private onJson: ((msg: JsonMsg) => void) | null = null;
    // HTTP 兜底指令的节流状态
    private _fallbackLast = { action: "", speed: -1, ts: 0 };

    get connected(): boolean {
        return this.ws?.readyState === WebSocket.OPEN;
    }

    connect(
        onStatus?: (connected: boolean) => void,
        onMotorStatus?: (status: MotorStatus) => void,
        onJson?: (msg: JsonMsg) => void,
    ) {
        this.onStatusChange = onStatus ?? null;
        this.onMotorStatus = onMotorStatus ?? null;
        this.onJson = onJson ?? null;
        this._doConnect();
    }

    private _doConnect() {
        if (this.ws && this.ws.readyState === WebSocket.OPEN) return;
        const protocol = location.protocol === "https:" ? "wss:" : "ws:";
        const url = `${protocol}//${location.host}/ws/control`;
        this.ws = new WebSocket(url);
        this.ws.binaryType = "arraybuffer";

        this.ws.onopen = () => {
            this.onStatusChange?.(true);
            if (this.reconnectTimer) { clearInterval(this.reconnectTimer); this.reconnectTimer = null; }
        };

        this.ws.onmessage = (e) => {
            if (!(e.data instanceof ArrayBuffer) || e.data.byteLength < 2) return;
            const dv = new DataView(e.data);
            const type = dv.getUint8(0);
            // JSON 消息: [0xDD, utf8_json...]
            if (type === 0xDD) {
                try {
                    const json = new TextDecoder().decode(e.data.slice(1));
                    const msg = JSON.parse(json) as JsonMsg;
                    this.onJson?.(msg);
                } catch {}
                return;
            }
            // 电机速度: [0xBB, left_int16, right_int16]
            if (type === 0xBB && e.data.byteLength >= 5) {
                const left = dv.getInt16(1, true) / 1000;
                const right = dv.getInt16(3, true) / 1000;
                this.onMotorStatus?.({ left, right });
            }
        };

        this.ws.onclose = () => {
            this.onStatusChange?.(false);
            if (!this.reconnectTimer) {
                this.reconnectTimer = window.setInterval(() => this._doConnect(), 2000);
            }
        };

        this.ws.onerror = () => { this.ws?.close(); };
    }

    // ---- 发送方法 ----
    private _sendJson(data: object) {
        if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
        const json = new TextEncoder().encode(JSON.stringify(data));
        const buf = new Uint8Array(1 + json.length);
        buf[0] = 0xDD;
        buf.set(json, 1);
        this.ws.send(buf.buffer);
    }

    sendJoystick(x: number, y: number) {
        if (this.ws && this.ws.readyState === WebSocket.OPEN) {
            const buf = new ArrayBuffer(3);
            const dv = new DataView(buf);
            dv.setUint8(0, 0xAA);
            dv.setInt8(1, Math.max(-128, Math.min(127, x)));
            dv.setInt8(2, Math.max(-128, Math.min(127, y)));
            this.ws.send(buf);
            return;
        }
        // WS 未连接时自动回退到已确认可用的 HTTP 通道，避免摇杆指令被静默丢弃
        this._httpFallback(x, y);
    }

    // 兜底：把摇杆向量映射为 /api/control 的离散动作（up/down/left/right/stop）
    private _httpFallback(x: number, y: number) {
        let action = "stop";
        let speed = 0;
        if (y > 0) { action = "up"; speed = y; }
        else if (y < 0) { action = "down"; speed = -y; }
        else if (x > 0) { action = "right"; speed = x; }
        else if (x < 0) { action = "left"; speed = -x; }

        const speedInt = Math.round(speed);
        const now = Date.now();
        const last = this._fallbackLast;
        // 限流：相同指令 300ms 内不重复；非 stop 指令最快 ~8 次/秒
        if (action === last.action && speedInt === last.speed && now - last.ts < 300) return;
        if (action !== "stop" && now - last.ts < 120) return;
        this._fallbackLast = {action, speed: speedInt, ts: now};
        // 非 stop 指令带 800ms 自动停车：即使 stop 丢失或页面关闭也不会持续驱动
        motor.action(action, speedInt, action === "stop" ? 0 : 800).catch(() => {});
    }

    sendAction(action: string, speed: number = 50, time: number = 0) {
        this._sendJson({ type: "action", action, speed, time });
    }

    sendRawCommand(cmd: string) {
        this._sendJson({ type: "raw_command", cmd });
    }

    sendRequestIp() {
        this._sendJson({ type: "ip" });
    }

    sendReinitialize() {
        this._sendJson({ type: "reinitialize" });
    }

    close() {
        if (this.reconnectTimer) { clearInterval(this.reconnectTimer); this.reconnectTimer = null; }
        this.ws?.close();
        this.ws = null;
    }
}

export const controlSocket = new ControlSocket();
