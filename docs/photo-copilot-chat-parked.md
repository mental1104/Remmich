# Photo Copilot 聊天草稿：暂停，不进候选

用户在本片进行中明确调整范围：AI先只读取已入库结果，提问入口留待后续。此分支从 `0d5b4d4` 单独保存尚未接线的聊天草稿，默认不合并、不推送、不用于当前产品完成率。不能从本分支起只读AI结果功能。

已写仅四个新Swift文件：完整required/nullable聊天DTO、安全错误、SSE字节分帧器、六路HTTP/流客户端草稿及共享合成JSON helper。尚未增加LibraryMutationClient/manager factory、任何Store/View/Viewer入口、脚本输入或产品开关；没有新测试函数。保存时仅做代码格式，不继续补逻辑、接线或测试。

固定参考服务为父 `b007d14d5`；root独立重跑后端既有Controller/Service共21项通过，是服务合成依赖合同证据，不是本Swift草稿或真实模型验收。Apple AsyncBytes文档仅用于核公开API，不能替代SDK编译。

NAS已做四文件格式及diff检查。没有swiftc，Swift编译/测试、HTTP/SSE/模型/设备均未执行；草稿仍可能存在并发、解析或生命周期遗漏。未push、启动CI、修改父pin或生产。旧候选与其他工作区保持不变；恢复聊天须重新取得范围授权并完成所有未验边界。
