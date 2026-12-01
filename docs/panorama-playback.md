# 原生全景视频播放

## 入口与投影证据

- `PanoramaVideoKind` 优先使用服务端 `projectionType`。文件名为 INSV 时始终走服务端双路布局验证，不能用其某一路作为已拼接全景。
- 未填服务端投影字段的近 2:1 视频，只把比例作为只读元数据检查的候选条件。使用当前 iOS SDK 的公开 `AVURLAssetShouldParseExternalSphericalTagsKey` 和 Core Media `ProjectionKind` 确认单目 360° 等距柱状；180°、立体打包和未知投影均不自动进入全景。
- 全景默认使用透视窗口；普通视频沿用 AVKit 与现有 PiP。首版不提供全景 PiP/AirPlay 视频路由，不会把未投影的纹理作为全景 PiP 输出。
- INSV 详情、封面和预取不请求生成；播放按钮才申请首窗。等待期间可以暂停或关闭。

## 原生渲染

`AVPlayer` 保持媒体、音频和时钟的唯一所有者。`AVPlayerItemVideoOutput` 提供解码帧，`CVMetalTextureCache` 将帧送入 Metal 透视着色器；没有第二个播放器或外部球体。

方向和垂直视场角存于 `VideoPlaybackSession`。画布尺寸变化只重算宽高比。拖拽绕经度并限制极点，双指缩放限制在 35–100 度；暂停时重画最后一帧。GPU 命令成功完成且 item/世代仍有效后才能撤下封面。最多三个 GPU 命令同时在途，主线程不阻塞等待 GPU。

实现参考 Apple 的 [AVFoundation 与 Metal 解码帧管线说明](https://developer.apple.com/videos/play/wwdc2022/110565/)，投影标签解析以当前 Xcode SDK 的公开头文件为准。

当前自定义渲染输出为 BGRA SDR；尚未宣称 HDR/EDR 色彩保真。它不能解决源片分辨率、近似拼接接缝、重力校平或 FlowState。

## INSV 私有 HLS

独立于普通 Fork 视频租约接口使用：

- `GET /api/fork/insta360-preview/:id/stream`：只读状态。
- `POST /api/fork/insta360-preview/:id/stream`：携带实际播放位置 `positionSeconds`，申请有界窗口。
- `GET /api/fork/insta360-preview/:id/stream/master.m3u8`：原生自适应 EVENT HLS。

`ready` 表示已有片段可起播，`complete` 才代表整段生成完成。首次申请后只读轮询，首窗使用约 120 秒的轮询预算（单次请求另有超时）；繁忙响应有界退避。起播后约每两秒按实际时钟申请窗口，连续失败最多五次，之后提供明确失败和人工重试。不会自动读取原始双鱼眼或等候整片 MP4 导出。缓存可能失效，因此 INSV 显式重试从零点重新起播，不对尚未生成的位置 seek。

播放列表、子列表、TS 都由公开 `AVURLAssetHTTPCookiesKey` 鉴权，Cookie 只覆盖同域本资产 `stream/` 路径。控制通道使用独立 URLSession，拒绝重定向，不使用共享 Cookie 存储或未公开请求头选项；URL 不携带账号 token。

进度条保留完整时长和已缓冲信息；滑块有效宽度与 seek 上限来自 AVPlayer 公布的 `seekableTimeRanges`。未生成位置不能触发随机跳转转码。

暂停、挂起、退出、换片、换号和换端点会取消控制任务；过期响应必须再验证账号、端点和 item 世代。已被服务端接收的单个有界窗口无法由当前协议远端中止，客户端只能停止后续申请；不声称取消了已开始的服务端进程。

## 验证方法与边界

- `PanoramaVideoTests`：投影分类、原生格式描述、无播放不生成、状态/POST 分离、Cookie 范围、错误响应和非法位置。
- `PanoramaRenderTests`：应用宿主中生成合成 MP4，经真实 AVPlayer 解码、Metal 绘制；检查 GPU 首帧、时钟推进、暂停后的方向/缩放像素变化和重排不重建 item。
- 现有视频、鉴权、HLS 与普通 PiP 相关测试一并纳入本次聚焦执行。聚焦测试不等同于全仓库测试。
- DEBUG 显式 UUID 验收可用既有真实详情页批次入口，记录点击前请求数、跨窗口 item 安装数、暂停后的请求数，并读回三个实际 Metal 视口 PNG。输入、真实资产 ID、素材、截图、完整日志和报告必须保存在仓库外。
- 约 8 Mbps 的网络条件必须实际施加并测量；清单包含三档或播放器有自适应能力，均不能作为弱网验收通过的依据。

实际构建与测试结果在本次 `change.log` 记录，尚未执行的真机触摸、分屏、声音听感及网络条件不得推断为通过。

## 内网清晰度的实际限制

当前 NAS 实现将两路鱼眼各自缩至 1280×1280，再拼成最高 1920×960；三档约为 4 Mbps、1 Mbps 和 280 kbps。这是整个球面的分辨率，局部透视视口不会获得与整张平面 1080p 相同的细节。两次真实内网观测分别选中约 4.68 Mbps 与 392 kbps，不能把网络吞吐或播放成功当作高清验收。

已拼接 MP4 使用鉴权原文件原生解码，保留该文件已有分辨率。原始 INSV 不能用双鱼眼原文件直放代替拼接。接近原片细节的路径需要服务端从高分辨率输入拼接、更高分辨率编码与分片缓存；先测 4K 档生成速度、设备持续解码及温升，再决定更高档。不能只放大 1920×960 输出或仅提高码率。服务端修改与部署未包含在本客户端交付中。

客户端可进一步提供自动/高清选择并显示实际解码分辨率，但固定高清会失去低档回退，不能同时承诺任何网络下均流畅。公开 `preferredPeakBitRate` 和 `preferredMaximumResolution` 都是上限，不能作为强制高清的下限。稳定播放还要求 NAS 生成速度持续超过播放消耗，内网带宽足以覆盖实际编码峰值，并留出缓冲余量；这些条件必须实测。

## 本次文件范围

- `Domain/Timeline/PanoramaVideo.swift`：投影选择与观看方向/FOV。
- `Infrastructure/Media/PanoramaVideoMetadata.swift`：原片格式描述的投影证据。
- `Infrastructure/Media/Insta360HLSPlayback.swift`：独立鉴权控制通道与原生流资产。
- `Infrastructure/Media/AuthenticatedVideoStreamSource.swift`、`MediaLibraryController.swift`：公开 Cookie 复用、原生投影元数据检查与配置入口。
- `Features/Shared/AssetViewer/PanoramaVideoSurface.swift`：透视 Metal 视图与 DEBUG 视口读回。
- 同目录 `VideoPlaybackSession.swift`、`ViewerVideoSurface.swift`、`ViewerVideoControls.swift`、`AssetViewerView.swift`：播放、取消、范围、手势与详情生命周期接入。
- `Infrastructure/VideoCohortAcceptance.swift`：仅显式 DEBUG UUID 批次可用的真实播放观测。
- `RemmichTests/PanoramaVideoTests.swift`、`PanoramaRenderTests.swift`、`VideoPlaybackSessionTests.swift`：合成协议、解码渲染与连接错误重试验证。
- `change.log`、`docs/fork-compatibility.md`、本文：实际验证记录与兼容性边界。
