# 计算

团队报单计算器的参考实现。成员按项目数量提交报单，管理员配置单价、比例或固定值，云端保存报单、结算和聊天。

这份代码只说明做法。里面没有可用的云端、签名和安装包，不能登录或覆盖安装作者正在使用的 App。

## 自己做一套

1. 在 Supabase 或 MemFire 新建一个自己的项目。
2. 在 SQL 编辑器里运行 `init_cloud.sql`，需要聊天图片删除时再运行 `upgrade_v3_1.sql`，需要负数单价和固定值时再运行 `upgrade_v3_2_signed_amounts.sql`。
3. 新建数据库后的初始账号是 `admin` / `admin123`。这只属于你新建的库。登录后立刻改掉密码。
4. 把项目 URL 和 Publishable Key 写进本机的 `.cloud_env`，不要提交这个文件：

```
SB_URL="https://你的项目.supabase.co"
PUB_KEY="你的 publishable key"
```

5. 运行 `一键打包安卓APK.command`。签名密码放在本机的 `.keystore_pass`，或在打包时输入。密钥库和生成的 apk 都不要提交。
6. 用 `启动局域网手机安装.command` 把你自己的安装包装到手机上。

源码里的 `__SUPABASE_URL__` 和 `__SUPABASE_PUBLIC_KEY__` 是占位符。打包时只写进当次安装包，不会写回源码。
