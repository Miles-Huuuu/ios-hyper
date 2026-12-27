# AppStore 与国区账号（`popsicle` / iOS 27）

> 分项目归档文档；总索引见 [项目总览与待办.md](file:///C:/Users/Yue/Documents/Hyper-IOS/%E9%A1%B9%E7%9B%AE%E6%80%BB%E8%A7%88%E4%B8%8E%E5%BE%85%E5%8A%9E.md)，历史演进见 [更新日志与技术档案.md](file:///C:/Users/Yue/Documents/Hyper-IOS/%E6%9B%B4%E6%96%B0%E6%97%A5%E5%BF%97%E4%B8%8E%E6%8A%80%E6%9C%AF%E6%A1%A3%E6%A1%88.md)。

---

## 一、2026-12-25 20:26 实测结果（`d68805d1...`）

- **日志来源**：[ios-log-20261225-202611.txt](file:///C:/Users/Yue/Documents/Hyper-IOS/_tools/ios-log-20261225-202611.txt)
- **用户反馈**：**AppStore 仍然显示美区内容**。

### 关键日志证据（实锤）
```text
3333: hakios: storekitd: overriding malformed storefront '94,29' -> '143465-19,29'
3352: hakios: storekitd: BAG FETCH attempt 0, storefront 143465-19,29, account H:c607d47a73 (...)
3587: hakios: AppStore: GET: authdiag: /v1/editorial/cn/groupings/178956?additionalPlatforms=...
3588: hakios: AppStore: GET: net: /v1/editorial/us/groupings/178956 after 1 tries: 404
3848: hakios: appstored: overriding malformed storefront '94,29' -> '143465-19,29'
```

---

## 二、根因分析

1. **`3dfb50e` 畸形 storefront 覆盖已生效**：`storekitd` 与 `appstored` 均已将 `'94,29'` 覆写为 `'143465-19,29'` 并带入 `BAG FETCH`。
2. **`4a935ab` 的 `/us -> /cn` 路径重写也已触发，但撞上 `HTTP 404`**：
   - 日志第 `3587` 行已打印 `/v1/editorial/cn/groupings/178956`（重写成功），但第 `3588` 行返回 **`404`**。
   - **原因**：`178956` 是 **美区 editorial grouping ID**，国区并不存在该 ID。AppStore / JetEngine 的 **本地缓存（首页卡片 JSON、JS bag/bootstrap、缓存的 storefront 路由）** 仍然保留着此前美区状态下发的数据和 ID，单靠 HTTP 层把路径从 `/us` 替换成 `/cn` **无法把美区 grouping ID 变成国区 grouping ID**。
3. **注**：日志第 `3588` 行 `net:` 打印仍为 `/us/...` 是因为打印的是原始 URL 变量（或重写前日志引用），实际 `authdiag` 发出的已是 `/cn/`。

---

## 三、待排查与修复方向（后续单独立项）

1. **先清本地缓存再重测**（成本最低）：排查并清理 AppStore / `appstored` / `amsaccountsd` / `JetEngine` 中缓存的 bag、首页卡片与 `storefront` 持久化状态（避免继续用美区 grouping ID `178956` 请求）。
2. **查 `amsaccountsd` / `AppStore` 首次拿到的真实 `BAG` 与 `grouping` 来源**：确认 `AMSBag` 返回的 `sf-api-url` / 首页入口 URL 是否仍携带 `us`，以及为何账号 `storefront` 原始值反复是畸形的 `94,29`（而不是正常 `143465-19,29`）。
3. **修复 `cn-path` 对未知美区 grouping ID 的副作用**：在彻底清掉美区源数据前，把已返回 404 的 `/v1/editorial/us/groupings/<id>` 强改 `/cn/` 会直接 404；需要从源头（Account storefront / Bag / 首页入口）让服务端下发国区首页 ID。
4. **注意**：需核查 `hakios_get.m` 中 `cn-path:` 为何在本次日志未见打印（可能被环缓冲冲掉，或走了不同日志级别），下次抓日志直接打开 AppStore 核对。
