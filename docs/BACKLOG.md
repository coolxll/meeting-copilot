# Meeting Copilot 待修清单与演进 Backlog

> 现场实战（2026-12-15《产研双周会》）发现的真实 Bug 与体验优化项，便于新会话直接承接。

---

## P0 / 近期必修 Bug

### 1. [已完成] 说话人重命名破坏性覆盖 & 级联坍缩（合并后无法拆回）
- **现场现象**：线下单麦会议改人名时（如 `发言人2` → `阿皮` → 后改 `王鑫`），多个原始声纹被合并成同一个人名后**再也拆不回去**；再改名会把多个人的段落连锅端一起改掉。
- **代码定位**：[SessionStore.swift](file:///Users/lynn/workspace/projects/meeting-copilot/Sources/MeetingCopilotCore/Storage/SessionStore.swift#L381-L420)
  1. `TranscriptSegment` 仅存单一 `speakerLabel`，改名时直接 `seg.speakerLabel = trimmedTo` 覆盖抹掉了原始声纹 ID（`发言人1` / `发言人2`）。
  2. `speakerAliases` 级联重写（`where existingValue == trimmedFrom`）把原本不同原始声纹指向的别名一并重写合并，且把显示名也当成了 alias key。
  3. 弹窗仅支持「应用到本场全部」，缺少按时间段切分能力（线下声纹漂移把前后两人聚成同一个 `发言人N` 时必踩）。
- **修复设计**：
  1. **无损保留原声纹**：为 `TranscriptSegment` 增加不可变的 `rawSpeakerLabel: String?`（向后兼容旧 JSONL），展示名通过映射/段落级覆盖呈现，支持随时按原声纹拆分或恢复原标签。
  2. **取消级联重写**：`speakerAliases` 仅以 `rawSpeakerLabel` 为 key，杜绝按显示名连坐修改其他声纹。
  3. **改名弹窗增加 3 档作用域**：
     - `仅改当前段`（修单句漂移）
     - `从此段起往后改`（最适合线下轮流汇报切人，不破坏前面已标对的段落）
     - `该原始声纹本场全部改`（基于 `rawSpeakerLabel` 精确作用且可撤销）

### 2. [已完成] 浮窗覆盖层（FloatingHUDPanel）难以拖动 & 展开时不在正中
- **现场现象**：浮窗覆盖层经常无法拖动位置，且有时打开后不在屏幕正中、歪在一边拉不回来。
- **代码定位**：[FloatingHUDPanel.swift](file:///Users/lynn/workspace/projects/meeting-copilot/Sources/MeetingCopilotApp/Views/FloatingHUDPanel.swift#L325-L355) & `resolveRestoredExpandedFrame`
  1. 展开态仅在顶部 42pt 空白区启用 `isMovableByWindowBackground`，但顶栏排满 SwiftUI 按钮/标签后鼠标事件常被控件截获；且 `isMaximizedMode` 或刘海屏收起态直接禁拖。
  2. 展开态恢复持久化的旧 `expandedFrame`，切屏/改分辨率后仅做屏幕边界 clamp，不会自动重新顶部居中。
- **修复设计**：
  1. 顶栏提供明确的**可拖拽手柄 / 空白拖拽区**（或通过原生 `performDrag(with:)`），避免被 SwiftUI 控件吃掉拖动事件。
  2. 增加**一键顶部居中**（双击顶栏空白处 + 菜单栏/右键菜单项），以及屏幕切换/分辨率变化时若偏离中心则提供自动重居中逻辑。

---

## P1 / Agent-First 高 ROI 体验增强

### 3. [已完成] `SKILL.md` 增加开会前 `dws` 钉钉日程自动回填规则
- **场景**：在 Agent-First 模式下用户说「开始开会」未指定标题时，自动调 `dws calendar event list --format json` 过滤 `status == confirmed` 的当前/即将开始会议，将标题与议程回填到 `meeting-copilot start --title ... --anchor ...`。
- **目标文件**：[skills/meeting-copilot/SKILL.md](file:///Users/lynn/workspace/projects/meeting-copilot/skills/meeting-copilot/SKILL.md)

### 4. [已完成] 基于会议议程文档的会后「语义发言人归位（Semantic Diarization）」
- **场景**：线下会议室单麦收音，声纹模型极易漂移；若会议有固定汇报顺序文档（如双周会文档），会后由 Agent 按「议程顺序 + 议题关键词 + 缺席跳过说明」自动批量重标 `transcript.jsonl` / `transcript.md` 发言人。
- **能力补齐**：可顺手给 `meeting-copilot` CLI 增加批量纠偏/重标能力（依赖上面 P0 #1 的 `rawSpeakerLabel` 无损模型）。
