# Contributing to LocalShare

謝謝你願意協助 LocalShare。歡迎回報問題、改善文件、補強測試，或提交功能提案。

## 開始之前

- 請先搜尋現有 Issues 與 Discussions，避免重複。
- 安全漏洞請依照 `SECURITY.md` 私下回報，不要建立公開 Issue。
- 大型功能建議先開 Discussion，確認方向後再投入實作。

## 本機建置

需要 macOS 13 或更新版本、Xcode Command Line Tools、`make` 與網路連線：

```bash
make fetch-cloudflared
make test
```

`make test` 會建立 Apple Silicon／Intel 通用 App，並驗證：

- localhost 來源限制與 loopback-only 監聽
- 隱藏檔與越界 symlink 防護
- GET、HEAD、404 與大型檔案串流
- cloudflared 固定 SHA-256

建立 DMG：

```bash
make dmg
```

## Pull Request

- 每個 PR 聚焦一個明確目的。
- 說明使用者影響、測試方式及必要的安全考量。
- UI 變更請附上前後截圖。
- 請勿提交 `build/`、`dist/`、憑證、金鑰或本機記錄。

提交程式碼即表示你同意依專案的 MIT License 授權該貢獻。
