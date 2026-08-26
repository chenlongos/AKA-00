import {useState, useRef, useEffect, useCallback} from "react";
import {api} from "../api";
import ControlButton from "../components/ControlButton.tsx";
import Page from "../components/Page";
import Card from "../components/Card";
import {S} from "../styles";
import {useViewportScale} from "../hooks/useViewportScale";

// 与后端 DemoInfo (web-server/src/services/demo.rs) 对齐: /api/demo/list
// 返回 {demos: DemoInfo[]}。这里只用 name/kind，path 留给后端。
interface DemoInfo { name: string; path: string; kind: string; }

const DemoPage = () => {
    const {scalePx} = useViewportScale();
    const [demos, setDemos] = useState<DemoInfo[]>([]);
    const [demoStatus, setDemoStatus] = useState("准备就绪");
    const [runningDemo, setRunningDemo] = useState<string | null>(null);
    const [demoLoading, setDemoLoading] = useState(false);
    const runningDemoRef = useRef<string | null>(null);

    const fetchDemoList = useCallback(() => { api.demo.list().then(data => setDemos(data.demos || [])).catch(() => {}); }, []);

    useEffect(() => { fetchDemoList(); }, [fetchDemoList]);

    const runDemo = async (name: string) => {
        if (runningDemoRef.current !== null) {
            setDemoLoading(true);
            try { await api.demo.stop(); } catch {}
            setDemoLoading(false);
            setDemoStatus(`${runningDemoRef.current} 已停止`);
            setRunningDemo(null);
            runningDemoRef.current = null;
            if (runningDemoRef.current === name || runningDemo === name) return;
        }
        setDemoStatus(`执行中: ${name}...`);
        setRunningDemo(name);
        runningDemoRef.current = name;
        try {
            const data = await api.demo.init(name);
            if (data.error) {
                setDemoStatus(data.pid ? "demo is already running" : `错误: ${data.error}`);
                if (!data.pid) { setRunningDemo(null); runningDemoRef.current = null; }
                return;
            }
            setDemoLoading(true);
            setTimeout(() => setDemoLoading(false), 5000);
        } catch (err) { setDemoStatus(`错误: ${err}`); setRunningDemo(null); runningDemoRef.current = null; }
    };

    const displayName = (name: string) => name.charAt(0).toUpperCase() + name.slice(1);

    const maxW = {width: "100%", maxWidth: scalePx(420)};

    return (
        <Page center>
            <h2 style={{fontSize: scalePx(17), fontWeight: 700, marginBottom: scalePx(2), marginTop: "20px"}}>Demo 控制台</h2>

            {/* ====== 本地 Demo ====== */}
            <div style={{...maxW, marginTop: scalePx(14)}}>
                <div style={{...S.rowBetween, marginBottom: scalePx(8)}}>
                    <h3 style={{fontSize: scalePx(14), fontWeight: 600, margin: 0}}>本地 Demo</h3>
                    <span style={{fontSize: scalePx(11), color: "var(--color-text-dim)"}}>
                        {runningDemo ? `运行中: ${displayName(runningDemo)}` : `${demos.length} 个可用`}
                    </span>
                </div>

                {demos.length === 0 ? (
                    <Card>
                        <div style={{textAlign: "center", padding: scalePx(24), color: "var(--color-text-muted)", fontSize: scalePx(13)}}>
                            未找到本地 Demo
                        </div>
                    </Card>
                ) : (
                    <div style={{display: "flex", flexDirection: "column", gap: scalePx(8)}}>
                        {demos.map(({name}) => {
                            const isRunning = runningDemo === name;
                            return (
                                <Card key={name} marginBottom={0} style={{
                                    border: isRunning ? "2px solid var(--color-success)" : "2px solid transparent",
                                    transition: "border-color 0.2s",
                                }}>
                                    <div style={{display: "flex", alignItems: "center", justifyContent: "space-between"}}>
                                        <div style={{display: "flex", alignItems: "center", gap: scalePx(10)}}>
                                            <span style={{
                                                width: scalePx(8), height: scalePx(8), borderRadius: "50%",
                                                background: isRunning ? "var(--color-success)" : "var(--color-bg-elevated)",
                                                boxShadow: isRunning ? "0 0 8px rgba(34,197,94,0.5)" : "none",
                                                transition: "all 0.3s",
                                                flexShrink: 0,
                                            }} />
                                            <div>
                                                <div style={{fontWeight: 600, fontSize: scalePx(14), textTransform: "capitalize"}}>{name}</div>
                                                <div style={{fontSize: scalePx(11), color: "var(--color-text-dim)", marginTop: 1}}>
                                                    {isRunning ? "● 运行中" : "○ 已停止"}
                                                </div>
                                            </div>
                                        </div>
                                        <ControlButton
                                            variant={isRunning ? "danger" : "success"}
                                            size="small"
                                            onClick={() => runDemo(name)}
                                            disabled={demoLoading && !isRunning}
                                            loading={demoLoading && isRunning}
                                        >
                                            {isRunning ? "停止" : "启动"}
                                        </ControlButton>
                                    </div>
                                </Card>
                            );
                        })}
                    </div>
                )}
            </div>

            {/* 本地状态 */}
            {demoStatus && demoStatus !== "准备就绪" && (
                <div style={{
                    ...maxW, marginTop: scalePx(6), textAlign: "center",
                    fontSize: scalePx(11), color: demoStatus.includes("错误") ? "var(--color-danger)" : "var(--color-text-dim)",
                }}>
                    {demoStatus}
                </div>
            )}

        </Page>
    );
};

export default DemoPage;
