# 原生日期、位置与评分管理

后续真实 HTTP 验收已在指定缓存服务镜像 `c15f4ca` 复现三项派生不稳定：显式时区被地理时区替换、0坐标变null、Rejected=-1变null。即时 PUT200 不能证明最终稳定；这不是当前本地服务源码或Swift执行的结论。详见 [隔离验收证据与边界](metadata-tags-http-acceptance-20261124.md)。保留功能与错误语义，待服务端核当前实现并独立修复/重验。

本独立切片从 `795fd39345528b84b573ebe32e85a63663fa7273` 创建，分支 `codex/feature-asset-metadata-management`。入口是资源详情的“编辑与管理 → Date, location and rating”。沿用 Remmich 的 SwiftUI 表单、当前认证通道及服务器；未修改服务端、官方 mobile、生成 SDK、今晚候选或生产数据。

## 已核对的真实契约

证据来自父 Fork `dev` `301d51044c41d7f67044c2e58d3bdb588737961c` 的 `server/src/controllers/asset.controller.ts`、`dtos/asset.dto.ts`、`dtos/exif.dto.ts`、`services/asset.service.ts`、`utils/access.ts`、`utils/date.ts`，并对照 `main` 同路 DTO/控制器及 Web 日期、位置、评分组件。客户端上游基线仍为 `672f02e`，本片没有同步上游。

| 操作 | 官方接口与确认 | 本页行为 |
| --- | --- | --- |
| 读取 | `GET /api/assets/:id`，`asset.read`，精确 200、同资源 ID | 每次重载、写前预检、写后回读都真正请求，不使用索引 GET 缓存 |
| 拍摄日期 | `PUT /api/assets/:id`，`dateTimeOriginal` 字符串 | 仅明确选择时发送含毫秒和固定 UTC 偏移的 ISO；服务端派生 `timeZone`。单项 DTO 无独立时区字段，不支持 null 清空 |
| 位置 | 同 PUT，latitude/longitude 成对、有限且范围合法 | 零坐标有效；不省略半边、不用零伪装清空，不调用 Photon 或其他公共坐标服务。当前 DTO 不支持清空 |
| 评分 | 同 PUT，`-1` 或 `1...5` 或 `null` | 保留时省略；Rejected=-1；清空明确编码 null。0 是非法新写值，读取的旧版 0 原样展示和保留 |
| 写权限 | `asset.update`，当前 owner，服务端锁定资源还要求 elevated session | 共享可读不等于可写；回收站资源先恢复；服务器的 401/403 等仍决定最终权限 |

所有 PUT 只编码用户选中的元数据键，不发送描述、可见性、收藏或 Live Photo 关联；只修改选中的资源，不修改配对动态资源。要求精确 200、同 ID/owner、同媒体类型/配对 ID，且选中字段实际出现并匹配。评分缺键不能当成明确 null。错误成功码、畸形/错资源响应和未知写入不能显示保存成功，也不会自动重发。

## 确认、并发与生命周期

表单字段默认 keep。审阅捕获固定补丁、完整读取快照与页面/账号代际；确认后 fresh GET 必须仍等于捕获快照，才允许一次 PUT。保存后另发 GET，重新获得可继续编辑的状态。这是并发预检，**不是 CAS 或原子事务**，预检与 PUT 之间仍存在竞态。

明确区分：未发送、已发送但结果未知、200 已确认但回读失败、当前回读已确认。停止等待不会声称回滚；已发送的未知结果只使当前账号读者失效，要求重读。账号/端点切换、页面退出会撤销旧发布权并取消请求；旧响应不能改变新页面，也不能消费旧确认。前后台切换停止等待，恢复后不自动重试。

写入使用现有 EXIF lock/SidecarWrite 机制，可能产生或更新 sidecar；不覆盖照片/视频原片。PUT 确认的是元数据保存，**不等于后台派生任务已经完成**。

## 日期分组联调仍未完成

现有发布链已经接通：`management.revision → AppShellView.syncNow → LibraryIndexSynchronizer → accepted generation → AppSessionController.photos/videos.bootstrap`。viewer 在场时暂存 accepted bootstrap，退出后发布；无需另加 Photos observer。

仍有两个有源码证据的边界，不能把详情更新当作时间线验收：

1. 服务端先更新 EXIF，再排 SidecarWrite；`JobService` 在 sidecar 成功后排 metadata extraction，后者才更新资源 `localDateTime`。因此紧随 PUT 的 GET/索引同步可能仍看到旧分桶字段。
2. 当前 incremental 仅重取最新两个桶和计数有变化的桶。历史月份内部改日期、计数不变时，已有记录可能保留旧排序。

后续最小 targeted refresh 建议：输入当前账号代际、assetID、读取时已知 old bucket（以当前 accepted index 为准）以及请求日期；在 fresh 资源 `localDateTime` 确认派生完成后，强制获取真实前后桶，即使两者相同或计数未变，再复用现有 accept/bootstrap 发布。旧桶来自 accepted index 比从 EXIF 猜测可靠；新桶应取服务端实际派生结果。`AssetMetadataPlan.baseline`、`patch.date`、`AssetMetadataSnapshot.localDateTime` 保留必要信息，但本片没有修改共享索引/时间线、添加每次全量同步或无限轮询。失败必须保留尚未完成的刷新状态，不能报告已重排。

## 已做与未做的验证

新增真实 `AssetMetadataStore → LibraryManagementController → LibraryMutationClient → URLSession` 的 33 个参数化场景，响应仅为独立合成字节。覆盖完整请求 body/省略与 null、日期/偏移、零和边界坐标、合法/非法评分、fresh GET 和精确状态、owner/回收站、写前远端变化、响应缺字段/错 ID/owner/zone、写后读取失败/变化、取消的三个阶段、账号/端点隔离。私有 URLProtocol 拦截所有 host，不访问真实网络；等待门在业务提前失败、取消、超时和清理时均可唤醒，无 sleep 猜测时序。

NAS 实际检查：SwiftFormat 0.64.5 对本次 Swift 文件格式化/静态 lint、shell 语法、合成 JSON 静态检查、`git diff --check`。NAS 无 Swift/Xcode，**编译、33 场景执行、HTTP 黑盒服务联调、sidecar/日期排序最终效果、iPhone/iPad 操作、官方客户端共存均未验证**。本片不触发 CI、不 push、不合入今晚候选。

标签树与当前照片的增删关系已在后续独立提交实现，见 [标签管理](asset-tag-management.md)，Swift/联调未验。后续阶段 4：日期派生/历史排序 targeted refresh 联调；共享相簿角色/成员管理；批量元数据与更多设备/辅助功能验收。日期/位置清空需要官方支持或另行定义兼容扩展，不以假值实现。

回退本独立提交即可移除入口/代码；已保存的元数据和 sidecar 不会因客户端回退自动恢复，恢复旧值需用户审阅后通过服务器正常修改。
