# LocalShare 隱私說明

更新日期：2026-07-24

LocalShare 不要求帳號，也不包含分析、廣告、遙測或使用者追蹤程式碼。App 僅在本機儲存上次輸入的資料夾或 localhost 網址，以及 cloudflared 的診斷記錄。

當你按下「開始分享」時，LocalShare 會啟動 Cloudflare Quick Tunnel。公開網址的請求與回應會經由 Cloudflare 網路中繼，因此 Cloudflare 可能依其服務條款與隱私權政策處理 IP 位址、連線時間及其他網路中繼資料，以提供分享功能。這些資料不會用於追蹤，也不會與使用者身分連結；LocalShare 開發者不會收到這些流量或診斷資料。App 的 Privacy Manifest 以「其他資料類型／App 功能」保守揭露這項第三方處理。

任何取得公開網址的人都可以查看分享內容。請勿分享密碼、私密檔案、資料庫或管理後台。按下「停止分享」或結束 App 後，該臨時網址會失效。

本機診斷記錄位於 `~/Library/Logs/LocalShare/cloudflared.log`。檔案達 1 MB 時會輪替為 `cloudflared.previous.log`，兩者都可由使用者自行刪除。
