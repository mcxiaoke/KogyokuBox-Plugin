# 追踪传送 `kogyoku.teleport`

按 `F12` 传送到游戏当前追踪目标，按 `F11` 传送到最近特殊奇波，也支持手动坐标、大地图 Alt+左键点击传送与自定义点位（仅当前地图）。

## 功能

- **追踪目标（默认 F12）**：读取 `MapStore.curTargetInfo`（当前追踪物）、任务追踪信息（`TaskStore` / `TaskManager` / `taskTraceInfos` 的触发点）或任务节点坐标；连续读取确认后传送
- **跨世界传送**：追踪任务目标在另一张地图时，调用游戏原生任务跳转 `PageTask.OpenTaskJumpTarget`，等待大地图跳转页并触发 `TeleportAndTraceNodeLogic`；`pageCommonTip` 确认弹窗通过宿主反射适配器调用 `OnClick_Confirm` 自动确认；到达目标世界并稳定 1.5 秒后再用原生传送流程落到任务位置（`cross_map` 可关闭）
- **手动坐标**：填写 X/Y/Z 后点击“传送到输入坐标”；`贴地传送` 关闭时按坐标直送
- **大地图 Alt+左键**：在大地图按住 Alt 点击左键即可传送到点击位置；落点采样从高空到地下全范围检测地面/水面并排除巨型谜题天花板碰撞体（`alt_click_map` 可关闭）。点击其他大世界地图时，可先通过游戏原生 `proxyCenter:RequestTransfer` 进入目标地图主城传送点，稳定后再在目标世界内执行点击传送（`map_click_cross` 可关闭）
- **最近特殊奇波（默认 F11）**：扫描当前地图 `ServerMap.m_ObjectServerDatas` 中的异色/闪光/星彩特殊奇波，结合 HUD 实时坐标、出生点与静态坐标表定位，自动选择距离最近的一只并贴地传送
- **自定义点位**：通过“保存当前位置为点位”按钮保存当前位置（名称留空自动命名“点位 N”）；点位清单按地图分组，可传送、更新、删除；同名同地图保存视为更新
- **状态行**：显示待命时的地图与当前位置、当前追踪目标，以及传送中/成功/失败原因

## 安全约定

- 仅当前地图内传送，坐标限制在 ±1,000,000 内
- 传送前先在原地探测目标地面（地形探针 + 碰撞体流式加载等待 + 地面射线采样），再调用游戏原生 `positionMgr:ClientTransferStartFlow` 完成加载、落地与位置同步；不直接写角色坐标，避免落到未加载区域后被游戏送回主城
- 目标地面未加载/传送超时/游戏拒绝时直接取消并提示，不盲降落点
- 与采集、星结模组共用 `package.loaded["__kogyoku_runner_lock"]` 运行锁，其他模组正在传送时拒绝抢占；停用或切图时取消
- 点位文件写入 `runtime/state/kogyoku.teleport/points.json`，清单目录写入 `catalog.json`

## 配置

见 `config.ui.json`：`x` / `y` / `z`、`snap_ground`、`point_name`、`selected_points`、`hotkey_tracked`、`hotkey_special`、`hotkey_selected`、`close_map`、`alt_click_map`、`map_click_cross`、`ground_search_height`、`ground_wait_sec`。

## 测试

`test.lua` 用假 LuaManager / 假 ctx 覆盖追踪目标传送、跨图/无目标/闪烁、共享锁互斥、手动坐标、点位增删改与持久化、大地图 Alt+左键点击传送、F11 最近特殊奇波和停用清理。
