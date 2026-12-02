# 共享图库标记核查

当前公开 PhotoKit 接口无法提供经可靠核验的、逐照片的 iCloud 共享图库归属标记。已核查本机构建使用的 iOS 27.2 SDK：PHAsset.sourceType 的 typeCloudShared 明确代表“共享相簿”，不能当成“共享图库”；PHAssetExtendedMetadata 只公开 caption、originalFilename 和 keywords。

这是一项基于已核查公开接口的能力判断，不意味着照片不在共享图库。不能把未知值上报为 false，也不能把共享相簿误标为共享图库。当前客户端没有伪造此字段，没有调用私有 API，没有部署服务端变化。该提醒保持未完成。

多租户存储优化应按内容摘要与实际原片校验设计独立的内容存储；不同账号的访问权、删除与保留期、相簿、照片身份和备份回执仍须分别维护。共享图库标签或不同 Apple 账号下的 Photos 标识不能直接充当跨租户文件引用计数依据。此项需要独立服务端方案，不能通过客户端虚构一个标记完成。

公开来源：
- [PHAssetSourceType](https://developer.apple.com/documentation/photos/phassetsourcetype)
- [PHAsset.extendedMetadata](https://developer.apple.com/documentation/photos/phasset/extendedmetadata)

核验设备：iPhone iOS 27.3；后续功能验收按用户最新要求迁至 iPadOS 27.3。不声称已在设备上读到了共享图库成员身份。
