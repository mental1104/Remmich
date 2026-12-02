# 共享图库标记可行性核查

结论：Immich 服务端可以保存已知的客户端自定义标记；但当前已核查的公开 PhotoKit 接口不能可靠取得逐照片的 iCloud「共享图库」归属，因此目前无法可靠实现自动读取并上传该标记。这条提醒原文询问“是否能”，本次以可行性核查结论闭环，不代表自动共享图库打标功能已实现。

核查了本机构建使用的 iOS 27.2 SDK 的 Photos、PhotosUI 公共头文件及 Swift 接口。PHAsset.sourceType 的 typeCloudShared 明确代表「共享相簿」，不能当成「共享图库」。PHAssetExtendedMetadata 仅公开 caption、originalFilename、keywords；系统照片界面显示的图库筛选和徽标不能直接推导为第三方逐资产的公开接口。

[Apple 的 PHAssetSourceType 文档](https://developer.apple.com/documentation/photos/phassetsourcetype)明确区分 Shared Album 来源。[extendedMetadata 文档](https://developer.apple.com/documentation/photos/phasset/extendedmetadata)说明额外属性按需获取；具体字段以本地公开 SDK 定义交叉核对。上述“没有可靠接口”的判断来自本次接口审计，而不是声称 Apple 文档直接宣布永远不支持。

服务端维护能力另有实际证据：只读检查本次 iPad 自动备份验收所创建的唯一合成 PNG，确认已有两条 JSON 对象元数据，其中一条为客户端 backup-origin。核查没有创建测试账号、修改真实照片或为此标记写入数据库。它证明现有元数据存储能维护已知事实，不证明已取得共享图库归属。

当前客户端不会虚构字段，不使用私有 API，不把未知归属上报为 false，也不把共享相簿误标为共享图库。本次未实现跨租户去重或以标签改写租户身份。后续若有公开可靠来源，可复用现有元数据维护路径；在此之前应保留 unknown 语义。

多租户存储优化需要独立设计：以完整原片摘要和真实字节核验判定内容，账号访问权、删除与保留期、相簿、资产身份及备份回执分别维护；共享图库标签及 Photos 本地标识不直接作为跨租户引用计数依据。这是后续建议，不是本次已经实施或验收的存储方案。

功能验收后续按用户要求仅操作 iPadOS 27.3 真机。没有声称在 iPad 或 iPhone 上成功读取了共享图库成员标记。
