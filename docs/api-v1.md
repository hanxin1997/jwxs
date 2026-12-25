# 同步服务 HTTP API 草案

状态：设计基线，尚未实现。客户端目前仅提供应用内 Workspace 接口，服务端不在本次版本范围内。

设计目标是让 Windows、Android、后续 Web 和 Apple 客户端连接作者自己部署的服务。新客户端必须能通过能力协商和格式迁移访问已有作品。服务端不得要求官方账号、外部托管或厂商推送。

## 公共约定

- 基础路径为 `/api/v1`。JSON 使用 UTF-8。时间用 UTC ISO 8601，作品内排序由明确的整数 position 表示。
- 每个作品使用不透明 ID。每个作品项另有版本号和独立 ID。客户端先把编辑事务写到 SQLite，再排队发送操作。
- 每项写入都提供 `baseVersion` 和稳定的 `operationId`。服务器对相同 operationId 幂等处理，客户端重试不得生成重复章节。
- 服务器接受写入时返回新版本号和服务器修订号。baseVersion 落后时返回 HTTP 409，附服务器当前版本和不丢稿所需的冲突标识。客户端保存本地分支供作者比对。
- 服务端不得用“最后写入者胜出”静默覆盖冲突章节。跨设备冲突保留两个可恢复版本。
- 认证令牌按用户和设备可独立撤销。令牌不包含于作品包和 AI 请求。生产连接需要 HTTPS 或作者管理的安全私网通道。

## 端点

| 方法和路径 | 用途 |
|---|---|
| `GET /capabilities` | 返回 API 版本、作品格式版本和可用的分页、历史、快照能力 |
| `POST /devices/pairings` | 用管理员批准的一次性配对码登记新设备 |
| `DELETE /devices/{deviceId}/credential` | 撤销遗失设备的令牌 |
| `GET /works?cursor=...` | 分页列出当前身份可以访问的作品 |
| `POST /works` | 创建作品 |
| `GET /works/{workId}/changes?after=...` | 以稳定游标增量读取作品变化和删除标记 |
| `POST /works/{workId}/operations` | 幂等提交作品操作，逐项检查 baseVersion |
| `GET /works/{workId}/entries/{entryId}/revisions` | 获取某一项的历史版本 |
| `POST /works/{workId}/snapshots` | 请求一致性备份快照 |
| `POST /works/{workId}/restore` | 从快照建立一份新的可恢复作品 |

每个作品端点在服务端核验作品级读写权限。未知字段须向前兼容地忽略或按文档报错，不能让旧版客户端看到空白成功。

## 作品项操作形状

```json
{
  "operationId": "device-generated-unique-id",
  "entryId": "entry-id",
  "baseVersion": 7,
  "operation": "update",
  "payload": {
    "title": "第七章",
    "body": "草稿内容",
    "volumeId": "volume-id",
    "position": 6
  }
}
```

成功响应返回 `operationId`、最终项版本和作品游标。冲突响应只返回该作品内比较所需的数据，不泄漏其他作品和其他用户的资料。冲突由客户端展示差异，用户选择后再提交一笔新操作。

## AI 边界

OpenAI 兼容模型请求由客户端按任务显式构造并发送给用户选择的渠道。作品同步 API 不接收 API 密钥，不自动调用模型，也不把模型输出当作已批准的作品修改。以后可选部署 AI 网关时，必须经独立授权、显示目标渠道和发送内容，并把模型草案与作者批准的写入分成不同操作。

## 发布前必须补的契约测试

1. 两次带相同 operationId 的提交只产生一个写入。
2. 两设备从同一 baseVersion 修改同一章时，第二笔返回 409，服务器历史中两份正文都可恢复。
3. 删除项随后与离线修改相遇时保留两个分支。
4. 撤销设备令牌后，读、写端点都拒绝此设备。
5. 设备分页、重试和重启后继续使用游标，不漏项、不重复应用。
6. 从快照恢复后，章节正文、顺序、笔记、人物卡和历史版本完整。
7. 服务端离线、备份磁盘损坏或版本不兼容时，客户端本机写作与完整作品包导出仍可用。
