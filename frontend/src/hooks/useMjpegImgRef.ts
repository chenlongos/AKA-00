import {useCallback, useRef} from "react";

// 1x1 透明 GIF：赋给 <img>.src 即可让浏览器放弃当前图片加载。
export const BLANK_PX = "data:image/gif;base64,R0lGODlhAQABAAAAACw=";

/// 挂到 MJPEG <img ref={...}> 上：元素被卸载（路由切页 / 条件渲染移除）时
/// 自动把 src 换成空白图触发 ERR_ABORTED，取消 multipart 长连接。
/// 实测（无头 Chrome + CDP）：仅把 <img> 从 DOM 移除**不会**取消 MJPEG 请求，
/// 车机推流线程会一直跑、display.set_streaming(true) 滞留 → 板载屏持续黑屏
/// （[display] fps_streaming=0 时"有人看流"即暂停屏显）。
export function useMjpegImgRef() {
    const elRef = useRef<HTMLImageElement | null>(null);
    return useCallback((el: HTMLImageElement | null) => {
        if (!el && elRef.current) elRef.current.src = BLANK_PX;
        elRef.current = el;
    }, []);
}
