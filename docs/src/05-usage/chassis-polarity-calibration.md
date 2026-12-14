# 底盘接线极性与标定（tt_pid / ESP32 闭环底盘）

面向**在这型小车上另写控制程序**的人（Python `run.py`、Blockly runner、自研上位机、直接喂串口的脚本）。
它讲的不是 API 怎么调，而是**底盘那套电机符号约定**，以及为什么"左右对调 + 整体反向"两个开关治不了
「点前进时两轮一正一反」这类单体差异。

接口用法见 [底盘 · 电机控制 API](./motor-control.md)，本文只补它背后的物理与代数。

---

## 1. 一句话结论

这块底盘（ESP32 固件，串口协议 `0xAA 0x55` 帧，后端代号 `tt_pid`）的**两条通道没有镜像概念**：
`CMD_SET_SPEEDS(0x13)` 的两个有符号数、`CMD_MOVE_DISTANCE(0x23)` 的 `dir`，用的是**同一套"通道1/通道2"符号约定**。
于是接线标定的可选变换只有「对调通道」和「两路同号取反」两类真正有用，**单路极性接反是它们覆盖不到的现象**——
必须给标定再加一个自由度（本项目已实现为 `[motor] invert = none|left|right|both`）。

---

## 2. 语义基准：正常线序

所有标定开关的语义都相对**正常线序**定义，而不是相对某台当前接错的车：

> **通道1 接左轮、通道2 接右轮、两路 `+` 都是前进。**（左/右以**车自身**为基准：摄像头/机械臂那端是"前"）

依据是板上实测（2026-12-14，172.16.11.14）：固件 `dir0..3` 恰好就是四种通道符号组合，且**不做左右镜像补偿**。
`dir0` 被固件标为"前进"、`dir2` 标为"左转"，这两个标签要同时成立，只有上面那一组解。

| dir | 通道1 | 通道2 | 线序正常时的车身现象 |
|---|---|---|---|
| 0 | `+` | `+` | 前进 |
| 1 | `-` | `-` | 后退 |
| 2 | `-` | `+` | 原地左转 |
| 3 | `+` | `-` | 原地右转 |

报文（大端，见 `cpp/csrc/src/tt_pid.cpp`）：

```
CMD_SET_SPEEDS   0x13  payload = struct.pack(">hh", ch1, ch2)   # ±100 钳位
CMD_MOVE_DISTANCE 0x23 payload = struct.pack(">BBi", dir, speed, target)  # target: 距离 mm / 角度 0.1°
CMD_GET_STATUS    0x21 rsp     = [state, m1_hi, m1_lo, m2_hi, m2_lo, distActive, distResult]
CMD_GET_ENCODER   0x22 rsp     = [c1(int32 BE), c2(int32 BE)]   # 累计脉冲，**物理通道序，不经标定**
```

---

## 3. 为什么两个开关不够

上层要的是"逻辑 (左轮, 右轮)"，物理发的是"通道 (1, 2)"。可做的变换里最常用的是：

- **对调通道**（`swap_lr`）
- **两路同时取反**（旧 `invert=true`）

这两个都保持同一个不变量：**两路同号 ↔ 两路反号**。也就是说，若线序真实偏差是"只有一个轮子的极性反了"
（发 `(+)` 时该轮后退），那么无论怎么对调、怎么两路同反，`(左,右)` 永远是一正一反——
**四种组合全试完现象不变，不是配置没生效，是配置空间少了一格。**

完整的标定群有 8 个元素（2 种通道映射 × 2² 种单路符号）。本项目取其中 4 个就够描述现实接线差异：

| 真实偏差 | 填法 |
|---|---|
| 线序正确 | `swap_lr=false`, `invert="none"` |
| 左右插头插错座（前进后退正常、只有左右转反） | `swap_lr=true`, `invert="none"` |
| 两路都反（前进后退反、左右转也反） | `swap_lr=false`, `invert="both"` |
| 两路都反 **且** 插错座（前进后退反、左右转正常） | `swap_lr=true`, `invert="both"` |
| **只有一个轮子往后退** | `invert="left"` 或 `"right"` = **往后退那个轮子**（`swap_lr` 按左右转是否正常另判） |

---

## 4. 实现约束（写别的控制程序时照着做）

1. **invert 按"轮子"命名，不按通道。** 下发顺序必须是**先按轮子取反、再对调通道**：

   ```cpp
   to_phys(l, r):   if (invert_left)  l = -l;
                    if (invert_right) r = -r;
                    if (swap_lr)      swap(l, r);
   ```

   这样现场两条判读彼此独立：点前进，**哪个轮子往后退就把 invert 填成那个轮子**；只有左右转反才填 swap_lr。
   反过来写（先对调再取反）会让 invert 的含义变成"哪个通道"，必须先判明插头有没有插错才能填对——
   一台车填错、而 OTA 又保留 config.toml，就会把错标定带过整批升级。

2. **回读要用逆变换，不能照抄下发。** 只允许"对调"和"两路同反"时两者写成一样是对的（各自对合且可交换）；
   一旦允许单通道取反，复合就不再自逆：

   ```cpp
   from_phys(l, r): if (swap_lr)      swap(l, r);
                    if (invert_left)  l = -l;
                    if (invert_right) r = -r;
   ```

   抄下发那段会把速度环的转速反馈算反（越追越偏）。

3. **`move_distance` 的 dir 由同一个变换诱导，别另写一张映射表。** 把 dir 查成符号、套 `to_phys`、再查回 dir：

   | 标定 | dir 置换 |
   |---|---|
   | `swap_lr` | `{2↔3}` |
   | `invert=both` | `{0↔1, 2↔3}` |
   | `invert=left` | `{0↔2, 1↔3}` |
   | `invert=right` | `{0↔3, 1↔2}` |

   注意后两行**不对称**（早前只写 `{0↔1,2↔3}` 时漏掉了单路情形）。`dir>3` 之类未知值原样转发，别猜。

4. **`brake`/`stop`/`sleep` 是通道对称操作，标定不参与。** `CMD_GET_ENCODER` 的累计脉冲是**物理通道序**，
   当前实现不做变换；若你用它算里程，要么自己套 `from_phys`，要么全程按通道号算，别一半换一半不换。

5. **生效时机**：`invert` 是启动时读一次的常量（改完必须重启进程）；`swap_lr` 有热改接口
   （`POST /api/config/motor`，写 `$AKA_HOME/motor_config.json`，Python/C++ 共用一份）。
   该文件存在时**覆盖** config.toml 的 `swap_lr`，但**不含 invert** —— 网页点过开关后只调 swap_lr 是调不全的。

6. **配置只在 `config.toml`**：标定是每台车一份的现场数据，放 `[motor]`；网页那个开关只管 `swap_lr`。

---

## 5. 台架判读与验证

车在桌面上推不动、手指伸不进轮缝时，**观察车体而不是轮子**：

- 发 `(+50, +50)`：标定正确 → 车身沿直线**平移**；仍有单路反号 → 车身**原地偏转**、几乎不平移。
- 发 `(+50, -50)`：应**原地右转**（左轮往前推）。
- 发 `(-50, -50)`：应整体**后退**。

六段探针（三条开环 + 三条闭环）能同时验住下发变换和 dir 置换表：

```sh
# 开环（走 set_speed）
curl -H "Origin: http://<板IP>" "http://<板IP>/api/motor/direct?left=50&right=50&duration=0.7"   # 期望：前进
curl -H "Origin: http://<板IP>" "http://<板IP>/api/motor/direct?left=50&right=-50&duration=0.7"  # 期望：原地右转
curl -H "Origin: http://<板IP>" "http://<板IP>/api/motor/direct?left=-50&right=-50&duration=0.7" # 期望：后退
# 闭环（走 move_distance，验 dir 置换）
curl -H "Origin: http://<板IP>" "http://<板IP>/api/control?action=up&distance=50&speed=60"; sleep 1; # 期望：前进
curl -H "Origin: http://<板IP>" "http://<板IP>/api/motor/direct?left=0&right=0"                     # 立即打断距离环
curl -H "Origin: http://<板IP>" "http://<板IP>/api/control?action=left&angle=60&speed=60"; sleep 1;  # 期望：左转
curl -H "Origin: http://<板IP>" "http://<板IP>/api/motor/direct?left=0&right=0"
curl -H "Origin: http://<板IP>" "http://<板IP>/api/control?action=right&angle=60&speed=60"; sleep 1; # 期望：右转
curl -H "Origin: http://<板IP>" "http://<板IP>/api/motor/direct?left=0&right=0"
```

坑：`/api/motor/direct` 的 `duration` 单位是**秒**（`run_motor` 按 `%fs` 用），`/api/control` 的 `time` 单位是**毫秒**，
`distance` 是**厘米**（内部换算成固件的毫米）。按毫秒传 `duration=800` 会让车连跑 13 分钟。

---

## 6. 硬件归位 vs 软件标定

首选仍是断电把插头/线序归位（全车队行为一致，固件 `dir0=(+,+)=前进` 也跟着正确，闭环无需标定）。
但**单路反号**要成对处理：电机的**电源线和编码器线必须一起对调**。只反电源线时，固件内部速度环拿到的
反馈符号跟着电机一起反才仍是负反馈；若只反电源不反编码器，那一路会变成**正反馈**（越转越猛），
这是软件标定救不了的。软件 `invert="left|right"` 对应的是"整条线一起反"的场景，安全。

现实限制：车轮电机引出的是**一整条排线**，没法只对调其中两根，所以这种单体只能走软件标定 + 重编推板。

---

## 7. 别把这三件事当成"配置没生效"

1. 改完 `invert` 没重启进程（它只在启动时读一次）。
2. `$AKA_HOME/motor_config.json` 存在，网页的 swap_lr 覆盖了 config.toml —— 两边看到的值不一致。
3. 走的是另一条控制路径：Python `run.py` / `src/base_control/` **完全没有 invert**，只有 `swap_lr`。
   两条路径不等价，别用一条路径的现象去断言另一条的开关坏了。

---

## 8. 车队与 OTA

- **出厂默认必须是 `swap_lr=false` + `invert="none"`**：`config.toml` 在 `aka-00-server --update` 时被整份保留，
  默认值写错会让一批线序正常的车升级后直接跑反。
- 反过来，这也意味着**已标定好的车升级不会丢标定**（要连配置一起换新用 `AKA_OTA_RESET_CONFIG=1`）。
- 旧值兼容：`invert = true/1/yes` → `both`，`false/none` → `none`，所以历史 config.toml 不需迁移。

---

## 9. 已知遗留

- 单路编码器无回读时，`/api/motor/status` 的那一路恒 0（界面显示 0、该路速度环没有反馈）。
  这与符号标定是**两件独立的事**，别把"转速显示 0"当成方向标定的证据——方向要看车身现象。
- 标定语义（尤其 `dir0..3` 的符号表）来自单台车实测；换一版 ESP32 固件后应重跑 §5 的闭环三段确认。
