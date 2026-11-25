# ai-usage-meter P0 詳細實作規格書（Zero-Ambiguity Implementation Blueprint）

- **文件編號**：`P0_DETAILED_SPEC_20261125`
- **制定日期**：2026-11-25
- **目標專案**：`/Users/mike/Projects/AI-work/ai-usage-meter`（Bundle ID：`com.mike.usagemeter`，基準版本：`v0.2.8` + `[Unreleased]`，Sparkle 版本：`2.9.4`）
- **前置基準文件**：`IMPROVEMENT_PROPOSAL_20261125.md`、`OPTIMIZATION_SPEC_20261125.md`、`docs/DISTRIBUTION.md`
- **適用對象**：負責按圖施工之系統工程師與自動化程式碼實作 Agent

---

## 第 1 節：範圍、處理順序與不變量保護清單

### 1.1 P0 實作範圍與施工相依順序總表

本規格書涵蓋三個最高優先級工程項目（`FIX-01`～`FIX-03`），並將與其共用底層寫檔邏輯的 `OPT-04`（憑證續期 TOCTOU 與快取鎖）及共用發版鏈路的 `OPT-05`（`generate-appcast.sh` 簽章與格式完整性）一併納入原子閉環實作，避免同一批檔案二次翻修。

| 規格編號 | 對應建議項 | 核心解決問題 | 目標達成結果 | 核心涉及檔案 | 施工順序與前置相依 |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **`FIX-01`** | `OPT-01`<br>`OPT-04` | 1. `Data.write(options: .atomic)` 以預設 `umask` 落地 `0o644`，導致 `~/.codex/auth.json` 與 `Claude/config.json` 權限外洩；快取與備份目錄為 `0o755`。<br>2. 續期前未重讀磁碟最新 Token（易與官方客戶端搶輪替單次有效 Refresh Token），寫回前未合併最新根 JSON（易洗掉官方設定）。<br>3. `ClaudeProvider.cachedKey` 與 `GeminiProvider.cachedCreds` 無鎖讀寫（且存在 `cachedCreds!` 強制解包競態）。 | 1. 新增 `AtomicSecureFile`，以 `open(..., O_WRONLY \| O_CREAT \| O_EXCL \| O_NOFOLLOW, 0o600)` 零權限空窗建立同目錄暫存檔，`fsync` 後 `rename` 原子替換（保留既有 symlink）。<br>2. `AppSupportCache` 與 `.UsageMeterBackups` 強制 `0o700`，啟動期與寫入期自動將既有 `0o755` 目錄與 `0o644` 憑證檔收斂至 `0o700`/`0o600`。<br>3. 實作同檔案非同步互斥鎖、續期前重讀、飛行中 400/401 重讀救援、寫回前根 JSON 合併，以及靜態快取 `NSLock` 同步，並納入 `--self-test`。 | - `Sources/UsageMeter/AtomicSecureFile.swift`（新增）<br>- `Sources/UsageMeter/AppSupportCache.swift`<br>- `Sources/UsageMeter/FileBackups.swift`<br>- `Sources/UsageMeter/ClaudeProvider.swift`<br>- `Sources/UsageMeter/CodexProvider.swift`<br>- `Sources/UsageMeter/GrokProvider.swift`<br>- `Sources/UsageMeter/GeminiProvider.swift`<br>- `Sources/UsageMeter/App.swift`<br>- `Sources/UsageMeter/main.swift`<br>- `Sources/UsageMeter/ParserSelfTests.swift` | **Step 1（最優先）**：<br>必須先完成 `AtomicSecureFile` 與 `--self-test` 擴充，使後續 `FIX-02` 的 CI Gate 能直接執行完整測試集。 |
| **`FIX-03`** | `OPT-03`<br>`OPT-05` | 1. `package.sh` 使用 `--deep` 破壞 Sparkle 2 巢狀簽章，且 `\|\|` fallback 在時間戳伺服器異常時靜默拔除 `--options runtime --timestamp`。<br>2. `scripts/notarize.sh` 忽略傳入 DMG 並重複呼叫 `package.sh` 編譯兩次；`make-dmg.sh` 漏簽 DMG 外層。<br>3. `scripts/generate-appcast.sh` 污染 `appcast/_staging/`、主路徑提前 `exit 0` 繞過 `REQUIRE_ED_SIGNATURE=1`，且備援 XML 漏標 `arm64`。 | 1. 移除 `--deep` 與 `\|\|` 降級分支，實作 Sparkle 2 六階段由內而外（Inside-Out）標準簽章與 `codesign --verify --deep --strict` 自檢。<br>2. `make-dmg.sh` 支援 `SKIP_PACKAGE=1`、保留框架 symlink（`cp -a`）與 Developer ID 外層 DMG 簽章；`notarize.sh` 前置驗證憑證並消除雙重編譯。<br>3. `generate-appcast.sh` 改用 `mktemp -d` + `trap`、補齊更新說明連結與 fallback `arm64`，並在覆寫目標檔前統一強制通過 `edSignature` 與 XML 校驗。 | - `package.sh`<br>- `make-dmg.sh`<br>- `scripts/notarize.sh`<br>- `scripts/generate-appcast.sh`<br>- `.gitignore`<br>- `appcast/_staging/`（清理未追蹤殘留） | **Step 2（次優先）**：<br>`FIX-02` 的 `release.yml` 直接呼叫 `make-dmg.sh` 與 `scripts/generate-appcast.sh`，故打包與簽章腳本必須先於 Workflow 定稿。 |
| **`FIX-02`** | `OPT-02` | 1. `release.yml` 於 `v*` tag 發版時未跑 `--self-test` 即產出 DMG、發布 GitHub Release 並更新 `main` 分支的 `appcast.xml`。<br>2. `release.yml` 推送 `appcast.xml` 回 `main` 時無 `git pull --rebase` 重試，公證期間若 `main` 前進即斷裂；私鑰寫入工作目錄且 `Secrets.swift` 未做字串轉義。<br>3. `build.yml` 宣告過寬的 `contents: write` 且重複觸發 `v*` tag。 | 1. `release.yml` 共用單一 `SCRATCH=.build`，於打包前強制通過 `swift run -c release UsageMeter --self-test`。<br>2. 私鑰改存 `$RUNNER_TEMP`（`0600`），補齊無頭 Keychain `set-key-partition-list`，並於推送 `main` 時實作最多 4 次 `git pull --rebase` 重試與 `sparkle:version` 防倒退守衛。<br>3. `build.yml` 降權為 `contents: read` 並移除 `tags: ["v*"]`。 | - `.github/workflows/build.yml`<br>- `.github/workflows/release.yml` | **Step 3（收尾串接）**：<br>將 Step 1 的 `--self-test` 與 Step 2 的打包／Appcast 管線串入 CI/CD 強制防線。 |

### 1.2 既有行為與相容性不變量保護清單（Invariants to Preserve）

實作上述修改時，**嚴格禁止破壞以下既有契約**：

1. **應用程式識別與自動更新金鑰不變**：
   - `CFBundleIdentifier` 維持 `com.mike.usagemeter`。
   - `SUFeedURL` 預設維持 `https://raw.githubusercontent.com/cpn565-stack/ai-usage-meter/main/appcast/appcast.xml`。
   - `SUPublicEDKey` 預設維持 `+M0RGQsB7Ivk8ZCt96TeHj1PMqcFa39r8ShE+l4FXts=`。
   - `CFBundleVersion`（`BUILD_NUMBER`）維持 `git rev-list --count HEAD` 單調遞增計算，不得改用 `github.run_number`。
2. **供應商讀寫邊界不變**：
   - **Gemini（`GeminiProvider`）**：續期後的新 `access_token` **僅**寫入 `~/Library/Application Support/UsageMeter/` 自家快取（`gemini-creds.json`、`gemini-acct-<slug>.json`），**絕不**改寫 `~/.aisw/profiles/antigravity/*/keyring-secret.json` 或共用 Keychain `gemini/antigravity`。
   - **Grok Bot（`GrokBotProvider`）**：維持純本機唯讀讀取 `~/Library/Application Support/Grok Bot/sand-client-persistence` 內之明文 blob，不連網、不碰 Keychain、不改動其檔案權限。
   - **Codex 多帳號去重規則**：維持依 `account_id` 去重且 `~/.codex` 優先作為 canonical home，續期 Token 僅寫回該帳號的 canonical `auth.json`。
3. **CLI 介面與退出碼相容**：
   - `UsageMeter --self-test`、`--self-test-parsers`、`--self-test-layout`、`--diagnose`（及 `--check`）、`--once`、`--refresh-claude` 旗標名稱與語意完全保留。
   - `--diagnose` 維持**絕對唯讀**（不發送網路請求、不修改磁碟檔案或目錄權限）；`--self-test` 維持**完全離線且隔離於暫存目錄**（不得讀寫使用者真實家目錄憑證或真實 `~/Library/Application Support/UsageMeter`）。
4. **本機自簽 Keychain 授權體驗相容**：
   - 未設定 `APPLE_CODESIGN_IDENTITY` 時，若本機登入鑰匙圈存在 `UsageMeter Self-Signed`（由 `setup-signing.sh` 建立），`package.sh` 仍優先採用 `UsageMeter Self-Signed` 簽署，確保使用者先前對 Keychain 按下的「永遠允許（Always Allow）」不會因每次重編而失效。
5. **偏好設定相容與未提交工作區保護**：
   - `UserDefaults` 所有鍵名完全不變；目前工作區 `Sources/UsageMeter/Prefs.swift` 的既有修改屬 `OPT-07`（P1 範疇），本次 P0 施工**不得回退或覆寫 `Prefs.swift`**。

---

## 第 2 節：`FIX-01`（對應 `OPT-01` + `OPT-04`）OAuth 憑證安全原子寫入、快取權限收緊與續期 TOCTOU 防護規格

### 2.1 已確認根因與完整影響路徑

經逐行清查 `Sources/UsageMeter/` 內全部檔案 I/O 與靜態狀態，確認以下根因與完整呼叫鏈路：

1. **原子寫入權限降級與短暫 `0o644` 競態視窗**：
   - **主路徑 A（Codex 憑證降級）**：`Sources/UsageMeter/CodexProvider.swift::refreshAndPersist(_:path:)`（第 `54-78` 行）於第 `76` 行呼叫 `try data.write(to: URL(fileURLWithPath: path), options: .atomic)` 後直接返回。Foundation 的 `.atomic` 內部在同目錄建立暫存檔時使用 `0666 & ~umask`（macOS 預設 `umask 0022` 下即為 `0o644`），`rename` 後將原本 `codex` CLI 建立為 `0o600` 的 `~/.codex/auth.json`（含明文 `access_token`、`refresh_token`、`id_token`）永久降級為 `-rw-r--r--`。呼叫入口為 `CodexProvider.fetch(account:)` 第 `278` 行（過期續期）與第 `283` 行（401 重試）。
   - **主路徑 B（Claude 設定檔未鎖權限）**：`Sources/UsageMeter/ClaudeProvider.swift::refreshAndPersist(_:)`（第 `83-113` 行）於第 `111` 行呼叫 `try cfgData.write(to: URL(fileURLWithPath: configPath), options: .atomic)` 覆寫 `~/Library/Application Support/Claude/config.json`，未設定 `0o600`。呼叫入口為 `ClaudeProvider.fetch()` 第 `131`、`136` 行，以及旁路 `Sources/UsageMeter/main.swift` 第 `10` 行（`--refresh-claude`）。
   - **旁路 C（Grok 寫入後才 `chmod` 的時間窗）**：`Sources/UsageMeter/GrokProvider.swift::refreshAndPersist(_:)`（第 `90-129` 行）於第 `125-127` 行先以 `.atomic`（`0o644`）覆寫 `~/.grok/auth.json`，再呼叫 `setAttributes([.posixPermissions: 0o600])`（且以 `try?` 忽略失敗），在落地與 `chmod` 之間存在可讀時間窗。呼叫入口為 `GrokProvider.fetch()` 第 `154`、`159` 行。
   - **旁路 D（Application Support 快取目錄 `0o755` 與先寫後 `chmod`）**：`Sources/UsageMeter/AppSupportCache.swift::directory`（第 `6-12` 行）呼叫 `createDirectory(at: dir, withIntermediateDirectories: true)` 未指定 `0o700`，使 `~/Library/Application Support/UsageMeter` 預設為 `0o755`（任何本機程序皆可 `readdir` 列舉 `gemini-acct-<email_slug>.json` 得知使用者所有 Google 帳號 Email）；`AppSupportCache.writeData(_:name:)`（第 `24-29` 行）同樣先以 `.atomic` 寫出 `0o644` 再 `try? setAttributes(0o600)`。呼叫點涵蓋 `ClaudeProvider.safeStorageKey()`（第 `41` 行：`claude-safe-storage.key` 明文 safeStorage 金鑰）、`GeminiProvider.saveCredsToCache(_:)`（第 `88` 行：`gemini-creds.json`）與 `GeminiProvider.saveAccountCache(_:_:)`（第 `290` 行：`gemini-acct-*.json`）。
   - **旁路 E（備份目錄 `.UsageMeterBackups` `0o755` 與複製權限繼承）**：`Sources/UsageMeter/FileBackups.swift::backupBeforeWrite(path:tag:keep:)`（第 `4-18` 行）於第 `10` 行建立 `.UsageMeterBackups` 未設 `0o700`，且第 `15` 行 `fm.copyItem(at: source, to: backup)` 會短暫繼承原檔（可能已被降級為 `0o644`）的權限直到第 `16` 行 `setAttributes`。
   - **旁路 F（符號連結破壞風險）**：若使用者以 dotfile 工具將 `~/.codex/auth.json` 或 `~/.grok/auth.json` 設為符號連結（symlink），直接對該路徑做 `rename` 會將 symlink 本身覆蓋為一般檔案，切斷連結同步。
2. **跨行程與同行程續期 TOCTOU 競態**：
   - `ClaudeProvider.fetch()`（第 `126` 行）、`CodexProvider.fetch(account:)`（第 `272` 行）、`GrokProvider.fetch()`（第 `150` 行）皆在開頭讀入整份 JSON 快照，隨後直接拿記憶體內的 `refreshToken` 呼叫 OAuth Token 端點，並在數百毫秒網路往返後將舊根字典（`s.cfg` / `a.root` / `s.root`）整包覆寫回磁碟：
     - **搶輪替風險**：Claude 與 OpenAI Codex 的 `refresh_token` 為單次輪替（Single-use Rotation）。睡眠喚醒瞬間若 `Claude.app` 或 `codex` CLI 已先行完成續期並寫入磁碟，UsageMeter 未重讀磁碟仍拿舊 `refresh_token` 請求，會觸發 400 `invalid_grant` 甚至觸發伺服端重放偵測（Replay Detection）撤銷整條 Refresh Token 家族。
     - **設定覆寫風險**：在 UsageMeter 等待網路續期或 401 重試期間，若使用者在 `Claude.app` 修改了 `mcpServers`、`darkMode` 或視窗位置，`ClaudeProvider.swift:108-111` 寫回舊 `s.cfg` 會將這些變更無聲抹除。
3. **無鎖可變靜態變數與強制解包崩潰風險**：
   - `Sources/UsageMeter/ClaudeProvider.swift:19`：`private static var cachedKey: Data?` 於 `nonisolated` 函式 `safeStorageKey()`（第 `32, 34, 40` 行）與 `loadStore()`（第 `61` 行）無鎖讀寫。
   - `Sources/UsageMeter/GeminiProvider.swift:33`：`private static var cachedCreds: Creds?` 未納入第 `34` 行的 `memLock`；更嚴重的是 `ensureCreds(forceRefresh:)` 第 `404-405` 行寫有：
     ```swift
     if cachedCreds == nil { cachedCreds = try loadCreds() }
     var creds = cachedCreds!
     ```
     當兩個非同步任務同時進入 `ensureCreds` 且其中一側進入第 `416` 行 `invalidateCredsCache()` 將 `cachedCreds = nil` 清空時，另一執行緒在第 `405` 行 `cachedCreds!` 將直接觸發強制解包崩潰（`EXC_BREAKPOINT`）。

### 2.2 狀態契約與不變量矩陣（Invariants & State Matrix）

```mermaid
sequenceDiagram
    participant Caller as Provider.fetch()
    participant Mutex as KeyedAsyncMutex
    participant Disk as 憑證檔 (0o600)
    participant Net as OAuth Token API

    Caller->>Mutex: lock(key: resolvedPath)
    Mutex-->>Caller: 取得獨佔鎖
    Caller->>Disk: Step 1: 續期前重讀最新憑證
    alt 磁碟 Token 已由外部更新且未過期
        Disk-->>Caller: 回傳新 Token (跳過網路請求)
        Caller->>Disk: tightenFilePermissionsIfNeeded(0o600)
        Caller->>Mutex: unlock(key)
    else 磁碟 Token 仍舊或已過期 (採用磁碟最新 refreshToken)
        Caller->>Net: Step 2: POST refresh_token
        alt HTTP 200 取得新 Token
            Caller->>Disk: Step 3: 重讀最新根 JSON 合併非 Token 欄位
            Caller->>Disk: Step 4: FileBackups (0o700 dir / 0o600 bak)
            Caller->>Disk: Step 5: open(.umtmp, O_CREAT|O_EXCL, 0o600) -> write -> fsync -> rename
            Caller->>Mutex: unlock(key)
        else HTTP 400/401 (飛行期間外部剛搶先輪替)
            Caller->>Disk: Step 2b: 二次重讀磁碟檢查是否已有外部新有效 Token
            alt 磁碟已出現更新且未過期之 Token
                Disk-->>Caller: 救援成功，回傳磁碟新 Token
            else 磁碟無新有效 Token
                Caller-->>Caller: 拋出 ProviderError.tokenExpired
            end
            Caller->>Mutex: unlock(key)
        end
    end
```

| 情境分類 | 觸發條件 | 檔案系統／記憶體狀態要求（Invariants） | 錯誤處理與回滾保證 |
| :--- | :--- | :--- | :--- |
| **新建私有目錄** | `UsageMeter` 快取目錄或 `.UsageMeterBackups` 不存在 | 建立後目錄權限必須為 `0o700`（`drwx------`）。 | 若父目錄無寫入權限，拋出 `POSIXError` / `CocoaError`。 |
| **既有寬鬆目錄收斂** | 目錄已存在但權限為 `0o755`（舊版遺留），且 `st_uid == geteuid()` | `ensurePrivateDirectory` 主動 `chmod(path, 0o700)` 收緊為 `0o700`。 | 若目錄非當前 UID 擁有，不強行 `chmod`，避免誤動系統目錄。 |
| **安全原子寫入（一般檔）** | 目標檔不存在，或已存在（含舊版遺留之 `0o644`） | 暫存檔以 `open(..., O_WRONLY \| O_CREAT \| O_EXCL \| O_NOFOLLOW, 0o600)` 建立並 `fchmod(fd, 0o600)`，全程零 `0o644` 視窗；完整寫入與 `fsync(fd)` 成功後才 `rename` 覆蓋目標檔，最終目標檔權限必為 `0o600`。 | 寫入、`fsync`、`close` 或 `rename` 任一步失敗時，`defer` 立即 `unlink(tmpPath)`，原目標檔內容與權限 100% 保持原狀、不留殘留檔。 |
| **安全原子寫入（Symlink）** | 目標路徑（如 `~/.codex/auth.json`）為指向實質檔案的符號連結 | 透過 `resolveTargetPath` 解析最終實質檔案路徑，在**實質目標檔同目錄**建立 `.umtmp` 並 `rename` 覆蓋實質目標檔；原符號連結維持 `S_IFLNK` 不被切斷，實質目標檔收緊為 `0o600`。 | 若符號連結迴圈（`> 32` 層）則拋出 `POSIXError(.ELOOP)`，拒絕寫入。 |
| **續期前外部已輪替** | 進入 `refreshAndPersist` 取得互斥鎖後，重讀磁碟發現 `access_token` 與傳入快照不同且距到期 `> 門檻`（Claude/Grok `120s`、Codex `300s`） | **禁止發送** OAuth 網路續期請求；直接採用磁碟最新 `Store`/`Auth`，並順手確保檔案權限收斂為 `0o600`。 | 若重讀磁碟失敗（檔案暫時損毀），退回使用傳入之記憶體快照繼續續期。 |
| **同行程多任務併發續期** | 多個非同步任務同時對同一憑證路徑觸發 `refreshAndPersist` 或 `GeminiProvider.ensureCreds` | 由 `KeyedAsyncMutex` 依鍵 FIFO 序列化；第一個任務完成寫盤釋放鎖後，後續排隊任務在「續期前重讀／記憶體重檢」直接命中新 Token，網路只打 1 次。 | 即使前序任務拋錯，`defer { mutex.unlock(key: ...) }` 保證喚醒下一個等待者，絕不死鎖。 |
| **跨行程飛行中搶輪替（HTTP 400/401）** | UsageMeter 與官方 App 同時讀取舊 Token 並同時發出網路續期，官方 App 先成功寫盤，UsageMeter 收到 HTTP `400` 或 `401` | 拋錯前再次重讀磁碟：若磁碟 `access_token` 已變更且距到期 `> 60s`，直接救援回傳磁碟新 Token；否則拋出 `ProviderError.tokenExpired`。 | 避免將正常的跨行程競爭誤報為紅字「Token 過期」。 |
| **寫回前外部修改非 Token 設定** | 網路續期等待期間，`Claude.app` 修改了 `config.json` 的 `mcpServers` 等非 Token 鍵，或 `codex` 修改了 `auth.json` 其他根鍵 | 寫檔前重讀磁碟最新根 JSON 作為基底字典，僅覆寫對應 Token 欄位（Claude 同時重讀最新 `tokenCache` 僅覆寫 `ccKey`）後再備份與原子寫入。 | 100% 保留外部客戶端在等待期間寫入的所有非 Token 設定。 |
| **啟動期歷史權限收斂與唯讀模式邊界** | GUI 啟動或 `--once`／`--refresh-claude` 執行 | 自動將既有 `UsageMeter` 快取目錄、既有 `.UsageMeterBackups` 收緊至 `0o700`，並將既有 `UsageMeter` 快取檔、`Claude/config.json`、`~/.codex*/auth.json`、`~/.grok/auth.json`（若存在且屬當前使用者、含 group/other 權限）收緊至 `0o600`，同時清除崩潰殘留 `.umtmp.*`。 | `--diagnose` / `--check` 嚴格禁止呼叫收斂函式（維持純唯讀）；`--self-test` 僅能對臨時測試目錄呼叫收斂函式。 |

### 2.3 精確程式碼級修改規格（Code-Level Blueprint）

#### A. 新增共用模組：`Sources/UsageMeter/AtomicSecureFile.swift`

建立新檔案 `Sources/UsageMeter/AtomicSecureFile.swift`，封裝零權限空窗 POSIX 原子寫入、符號連結安全解析、私有目錄收斂與非同步鍵值互斥鎖：

```swift
import Foundation
import Darwin

/// 依字串鍵序列化非同步續期區段，具備同步 `unlock(key:)` 以支援 `defer` 零競態釋放，
/// 且不要求閉包捕獲 `[String: Any]` 跨越 `@Sendable` 邊界（完全相容 Swift 5.9+）。
final class KeyedAsyncMutex: @unchecked Sendable {
    static let shared = KeyedAsyncMutex()

    private let stateLock = NSLock()
    private var activeKeys: Set<String> = []
    private var waitQueues: [String: [CheckedContinuation<Void, Never>]] = [:]

    func lock(key: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            if !activeKeys.contains(key) {
                activeKeys.insert(key)
                stateLock.unlock()
                continuation.resume()
            } else {
                waitQueues[key, default: []].append(continuation)
                stateLock.unlock()
            }
        }
    }

    func unlock(key: String) {
        stateLock.lock()
        let next: CheckedContinuation<Void, Never>?
        if var queue = waitQueues[key], !queue.isEmpty {
            next = queue.removeFirst()
            if queue.isEmpty {
                waitQueues.removeValue(forKey: key)
            } else {
                waitQueues[key] = queue
            }
        } else {
            activeKeys.remove(key)
            next = nil
        }
        stateLock.unlock()
        next?.resume()
    }
}

enum AtomicSecureFile {
    static let tempMarker = ".umtmp."
    private static let maxSymlinkDepth = 32

    /// 解析目標路徑：若目標檔本身是 symlink，解析至最終實質路徑（保留使用者 dotfile symlink 不被 rename 切斷）；
    /// 若目標檔尚未存在，則解析其父目錄 symlink。超過 32 層迴圈拋出 ELOOP。
    static func resolveTargetPath(_ rawPath: String, fileManager: FileManager = .default) throws -> String {
        var current = (rawPath as NSString).expandingTildeInPath
        if !current.hasPrefix("/") {
            current = URL(fileURLWithPath: fileManager.currentDirectoryPath)
                .appendingPathComponent(current).path
        }

        for _ in 0..<maxSymlinkDepth {
            var st = stat()
            if lstat(current, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    let dest = try fileManager.destinationOfSymbolicLink(atPath: current)
                    if dest.hasPrefix("/") {
                        current = URL(fileURLWithPath: dest).standardizedFileURL.path
                    } else {
                        let parent = (current as NSString).deletingLastPathComponent
                        current = URL(fileURLWithPath: parent)
                            .appendingPathComponent(dest).standardizedFileURL.path
                    }
                    continue
                }
                return current
            } else if errno == ENOENT {
                let parent = URL(fileURLWithPath: (current as NSString).deletingLastPathComponent)
                    .resolvingSymlinksInPath()
                let name = (current as NSString).lastPathComponent
                return parent.appendingPathComponent(name).path
            } else {
                throw posixError(errno, path: current)
            }
        }
        throw posixError(ELOOP, path: rawPath)
    }

    /// 確保目錄存在，並強制收緊為 POSIX `0o700`（對既有 `0o755` 目錄亦主動收斂）。
    static func ensurePrivateDirectory(at url: URL, fileManager: FileManager = .default) throws {
        let resolvedDir = url.resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        if !fileManager.fileExists(atPath: resolvedDir, isDirectory: &isDir) {
            try fileManager.createDirectory(
                atPath: resolvedDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } else if !isDir.boolValue {
            throw posixError(ENOTDIR, path: resolvedDir)
        }

        var st = stat()
        guard stat(resolvedDir, &st) == 0 else {
            throw posixError(errno, path: resolvedDir)
        }
        if st.st_uid == geteuid() && (st.st_mode & 0o777) != 0o700 {
            guard Darwin.chmod(resolvedDir, mode_t(0o700)) == 0 else {
                throw posixError(errno, path: resolvedDir)
            }
        }
    }

    /// 在目標實質檔案相同父目錄下，以 `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW` 與 `0o600` 建立專用暫存檔，
    /// 完整寫入並 `fsync` 後以 `rename` 原子替換目標檔，全程零 `0o644` 權限空窗。
    static func writePrivateData(
        _ data: Data,
        to filePath: String,
        permissions: mode_t = 0o600,
        fileManager: FileManager = .default
    ) throws {
        let resolvedPath = try resolveTargetPath(filePath, fileManager: fileManager)
        var targetStat = stat()
        if stat(resolvedPath, &targetStat) == 0 && (targetStat.st_mode & S_IFMT) == S_IFDIR {
            throw posixError(EISDIR, path: resolvedPath)
        }

        let parentPath = (resolvedPath as NSString).deletingLastPathComponent
        let baseName = (resolvedPath as NSString).lastPathComponent
        var isDir: ObjCBool = false
        if !fileManager.fileExists(atPath: parentPath, isDirectory: &isDir) {
            try fileManager.createDirectory(atPath: parentPath, withIntermediateDirectories: true)
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        var fd: Int32 = -1
        var tmpPath = ""
        for _ in 0..<3 {
            let candidate = (parentPath as NSString).appendingPathComponent(
                ".\(baseName)\(tempMarker)\(pid).\(UUID().uuidString)"
            )
            fd = Darwin.open(candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
            if fd >= 0 {
                tmpPath = candidate
                break
            }
            if errno != EEXIST {
                throw posixError(errno, path: candidate)
            }
        }
        guard fd >= 0 else {
            throw posixError(EEXIST, path: resolvedPath)
        }

        var shouldUnlinkTmp = true
        var fdOpen = true
        defer {
            if fdOpen { _ = Darwin.close(fd) }
            if shouldUnlinkTmp && !tmpPath.isEmpty { _ = Darwin.unlink(tmpPath) }
        }

        // 防止嚴格 umask 剝除 owner 讀寫位元，強制精確對齊 permissions（預設 0o600）
        if Darwin.fchmod(fd, permissions) != 0 {
            throw posixError(errno, path: tmpPath)
        }

        if !data.isEmpty {
            try data.withUnsafeBytes { rawBuffer in
                guard let basePtr = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = Darwin.write(fd, basePtr.advanced(by: offset), rawBuffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        throw posixError(errno == 0 ? EIO : errno, path: tmpPath)
                    }
                }
            }
        }

        if Darwin.fsync(fd) != 0 {
            throw posixError(errno, path: tmpPath)
        }
        fdOpen = false
        if Darwin.close(fd) != 0 {
            throw posixError(errno, path: tmpPath)
        }

        if Darwin.rename(tmpPath, resolvedPath) != 0 {
            throw posixError(errno, path: resolvedPath)
        }
        shouldUnlinkTmp = false

        // Best-effort 同步父目錄 entry
        let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
    }

    /// 若既有一般檔屬於當前使用者且含有 group/other 權限位元（如舊版遺留 `0o644`），無損內容收緊為 `0o600`。
    static func tightenFilePermissionsIfNeeded(atPath rawPath: String, fileManager: FileManager = .default) {
        guard let resolved = try? resolveTargetPath(rawPath, fileManager: fileManager) else { return }
        var st = stat()
        guard stat(resolved, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == geteuid() else { return }
        if (st.st_mode & 0o077) != 0 {
            _ = Darwin.chmod(resolved, mode_t(0o600))
        }
    }

    /// 啟動期一次性收斂既有快取目錄、備份目錄與曾被舊版寫成 `0o644` 的憑證檔（支援傳入隔離目錄供 `--self-test` 驗證）。
    static func convergeUserCredentialPermissions(
        homeDirectory: String = NSHomeDirectory(),
        appSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        let homeURL = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        let supportBase = appSupportDirectory ?? (
            fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? homeURL.appendingPathComponent("Library/Application Support", isDirectory: true)
        )

        // 1. UsageMeter 自家快取目錄（0o700）與內部檔案（0o600 + 清除殘留 .umtmp.）
        let cacheDir = supportBase.appendingPathComponent("UsageMeter", isDirectory: true)
        if fileManager.fileExists(atPath: cacheDir.path) {
            try? ensurePrivateDirectory(at: cacheDir, fileManager: fileManager)
            tightenDirectoryEntries(in: cacheDir, removeStaleTemps: true, fileManager: fileManager)
        }

        // 2. Claude / Grok 憑證與對應 .UsageMeterBackups
        let claudeDir = supportBase.appendingPathComponent("Claude", isDirectory: true)
        let grokDir = homeURL.appendingPathComponent(".grok", isDirectory: true)
        var candidateCredFiles: [URL] = [
            claudeDir.appendingPathComponent("config.json"),
            grokDir.appendingPathComponent("auth.json"),
        ]
        var candidateBackupDirs: [URL] = [
            claudeDir.appendingPathComponent(".UsageMeterBackups", isDirectory: true),
            grokDir.appendingPathComponent(".UsageMeterBackups", isDirectory: true),
        ]

        // 3. ~/.codex 與所有 ~/.codex-* 帳號目錄
        let defaultCodex = homeURL.appendingPathComponent(".codex", isDirectory: true)
        var codexHomes: [URL] = [defaultCodex]
        if let rootItems = try? fileManager.contentsOfDirectory(
            at: homeURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for item in rootItems where item.lastPathComponent.hasPrefix(".codex-") {
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                    codexHomes.append(item)
                }
            }
        }
        for home in codexHomes {
            candidateCredFiles.append(home.appendingPathComponent("auth.json"))
            candidateBackupDirs.append(home.appendingPathComponent(".UsageMeterBackups", isDirectory: true))
            removeStaleTempFiles(in: home, fileManager: fileManager)
        }
        removeStaleTempFiles(in: claudeDir, fileManager: fileManager)
        removeStaleTempFiles(in: grokDir, fileManager: fileManager)

        for credURL in candidateCredFiles {
            tightenFilePermissionsIfNeeded(atPath: credURL.path, fileManager: fileManager)
        }
        for backupDir in candidateBackupDirs where fileManager.fileExists(atPath: backupDir.path) {
            try? ensurePrivateDirectory(at: backupDir, fileManager: fileManager)
            tightenDirectoryEntries(in: backupDir, removeStaleTemps: true, fileManager: fileManager)
        }
    }

    private static func tightenDirectoryEntries(
        in dir: URL,
        removeStaleTemps: Bool,
        fileManager: FileManager
    ) {
        guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            if removeStaleTemps && item.lastPathComponent.contains(tempMarker) {
                try? fileManager.removeItem(at: item)
                continue
            }
            tightenFilePermissionsIfNeeded(atPath: item.path, fileManager: fileManager)
        }
    }

    private static func removeStaleTempFiles(in dir: URL, fileManager: FileManager) {
        guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.contains(tempMarker) {
            try? fileManager.removeItem(at: item)
        }
    }

    private static func posixError(_ code: Int32, path: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSFilePathErrorKey: path,
                NSLocalizedDescriptionKey: "\(String(cString: strerror(code))) (\(path))"
            ]
        )
    }
}
```

#### B. 修改 `Sources/UsageMeter/AppSupportCache.swift`（完整替換）

將預設呼叫與測試可注入 `baseDirectory: URL? = nil` 統一走 `AtomicSecureFile`：

```swift
import Foundation

/// Application Support 檔案快取 — 避免每次 refresh 都碰 Keychain 彈密碼。
/// 僅存本機專用資料（UsageMeter 自己的 token 快取、Claude Safe Storage 金鑰副本）。
enum AppSupportCache {
    static var directory: URL {
        directory(baseDirectory: nil)
    }

    static func directory(baseDirectory: URL? = nil, fileManager: FileManager = .default) -> URL {
        let base = baseDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("UsageMeter", isDirectory: true)
        try? AtomicSecureFile.ensurePrivateDirectory(at: dir, fileManager: fileManager)
        return dir
    }

    static func fileURL(_ name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default) -> URL {
        directory(baseDirectory: baseDirectory, fileManager: fileManager).appendingPathComponent(name)
    }

    static func readData(_ name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default) -> Data? {
        let url = fileURL(name, baseDirectory: baseDirectory, fileManager: fileManager)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: url.path, fileManager: fileManager)
        return try? Data(contentsOf: url)
    }

    static func writeData(_ data: Data, name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        let url = fileURL(name, baseDirectory: baseDirectory, fileManager: fileManager)
        try? AtomicSecureFile.writePrivateData(data, to: url.path, fileManager: fileManager)
    }

    static func remove(_ name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        let url = fileURL(name, baseDirectory: baseDirectory, fileManager: fileManager)
        try? fileManager.removeItem(at: url)
    }
}
```

#### C. 修改 `Sources/UsageMeter/FileBackups.swift`（第 `4-18` 行 `backupBeforeWrite`）

將備份目錄強制設為 `0o700`（解析目標路徑後於實質父目錄建立 `.UsageMeterBackups`），並直接以 `AtomicSecureFile.writePrivateData` 寫出 `0o600` 備份檔，消除 `copyItem` 短暫繼承原檔 `0o644` 權限與同毫秒檔名衝突問題：

```swift
// Before (Sources/UsageMeter/FileBackups.swift:4-18)
    static func backupBeforeWrite(path: String, tag: String, keep: Int = 3) throws {
        let fm = FileManager.default
        let source = URL(fileURLWithPath: path)
        guard fm.fileExists(atPath: source.path) else { return }

        let dir = source.deletingLastPathComponent().appendingPathComponent(".UsageMeterBackups", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let stamp = backupStamp()
        let prefix = "\(source.lastPathComponent).\(tag)."
        let backup = dir.appendingPathComponent("\(prefix)\(stamp).bak")
        try fm.copyItem(at: source, to: backup)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        pruneBackups(in: dir, prefix: prefix, keep: keep)
    }

// After
    static func backupBeforeWrite(path: String, tag: String, keep: Int = 3) throws {
        let fm = FileManager.default
        let resolvedPath = (try? AtomicSecureFile.resolveTargetPath(path, fileManager: fm)) ?? path
        let source = URL(fileURLWithPath: resolvedPath)
        guard fm.fileExists(atPath: source.path) else { return }
        let sourceData = try Data(contentsOf: source)

        let dir = source.deletingLastPathComponent().appendingPathComponent(".UsageMeterBackups", isDirectory: true)
        try AtomicSecureFile.ensurePrivateDirectory(at: dir, fileManager: fm)

        let stamp = backupStamp()
        let prefix = "\(source.lastPathComponent).\(tag)."
        var backup = dir.appendingPathComponent("\(prefix)\(stamp).bak")
        if fm.fileExists(atPath: backup.path) {
            backup = dir.appendingPathComponent("\(prefix)\(stamp)-\(UUID().uuidString.prefix(6)).bak")
        }
        try AtomicSecureFile.writePrivateData(sourceData, to: backup.path, fileManager: fm)
        pruneBackups(in: dir, prefix: prefix, keep: keep)
    }
```

#### D. 修改 `Sources/UsageMeter/ClaudeProvider.swift`（第 `19-113` 行）

1. 為 `cachedKey` 加上 `keyLock = NSLock()` 存取器 `getCachedKey()` / `setCachedKey(_:)`。
2. 為 `loadStore` 與 `refreshAndPersist` 加上具預設值的 `configFilePath: String = configPath`、`keyOverride: Data? = nil` 與 `postToken: TokenRequester`（既有呼叫端 `loadStore()`、`refreshAndPersist(store)` 零改動）。
3. 實作 `KeyedAsyncMutex` 互斥、續期前重讀（`expiresAt > now + 120s` 且 Token 已變更時直接採用）、飛行中 400/401 重讀救援、寫回前重讀最新 `config.json` 與最新 `tokenCache` 合併，並以 `AtomicSecureFile.writePrivateData` 寫回：

```swift
// Before (Sources/UsageMeter/ClaudeProvider.swift:19-113)
    private static var cachedKey: Data?
    private static let keyFileName = "claude-safe-storage.key"
    ...

// After
    typealias TokenRequester = (_ url: String, _ headers: [String: String], _ body: [String: Any]) async throws -> (Int, Data)

    private static let keyLock = NSLock()
    private static var cachedKey: Data?
    private static let keyFileName = "claude-safe-storage.key"

    private static func getCachedKey() -> Data? {
        keyLock.lock(); defer { keyLock.unlock() }
        return cachedKey
    }

    private static func setCachedKey(_ key: Data?) {
        keyLock.lock(); defer { keyLock.unlock() }
        cachedKey = key
    }

    struct Store {
        var cfg: [String: Any]
        var tokenCache: [String: Any]
        var ccKey: String
        var entry: [String: Any]
        var decKey: Data
        var cacheKey: String      // 這個 store 是從哪個 config 鍵讀出來的(寫回時用同一個)
    }

    static func safeStorageKey() throws -> Data {
        if let k = getCachedKey() { return k }
        if let disk = AppSupportCache.readData(keyFileName), !disk.isEmpty {
            setCachedKey(disk)
            return disk
        }
        guard let k = Keychain.genericPassword(service: keychainService, account: keychainAccount) else {
            throw ProviderError.noCredentials("Keychain『\(keychainService)』(需允許存取)")
        }
        setCachedKey(k)
        AppSupportCache.writeData(k, name: keyFileName)
        return k
    }

    /// 讀 config.json + 解密 tokenCache,取出 claude_code 那組與相關資訊。
    /// 優先讀 oauth:tokenCacheV2(Claude.app 現用),退回舊的 oauth:tokenCache。
    static func loadStore(configFilePath: String = configPath, keyOverride: Data? = nil) throws -> Store {
        guard let cfgData = FileManager.default.contents(atPath: configFilePath),
              let cfg = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any] else {
            throw ProviderError.noCredentials("Claude config.json")
        }
        let key = try keyOverride ?? safeStorageKey()
        var lastErr: Error?
        for cacheKey in cacheKeysPreferred {
            guard let enc = cfg[cacheKey] as? String else { continue }
            let plain: Data
            do {
                plain = try Crypto.decryptElectronV10(base64Value: enc, keychainPassword: key)
            } catch {
                if keyOverride == nil {
                    setCachedKey(nil)
                    AppSupportCache.remove(keyFileName)
                }
                lastErr = error
                continue
            }
            guard let tc = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
                lastErr = ProviderError.decrypt("\(cacheKey) 解出非 JSON"); continue
            }
            var ccKey: String?
            for (k, v) in tc where k.contains("claude_code") && v is [String: Any] { ccKey = k; break }
            if ccKey == nil {
                for (k, v) in tc { if let d = v as? [String: Any], d["subscriptionType"] is String { ccKey = k; break } }
            }
            guard let ck = ccKey, let entry = tc[ck] as? [String: Any] else {
                lastErr = ProviderError.parse("\(cacheKey) 內找不到 claude_code entry"); continue
            }
            return Store(cfg: cfg, tokenCache: tc, ccKey: ck, entry: entry, decKey: key, cacheKey: cacheKey)
        }
        throw lastErr ?? ProviderError.noCredentials("Claude oauth:tokenCache(V2/V1 皆無)")
    }

    /// 用 refresh token 續期,更新 entry,re-encrypt 後原子寫回 config.json(0o600)。
    static func refreshAndPersist(
        _ store: Store,
        configFilePath: String = configPath,
        keyOverride: Data? = nil,
        postToken: TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) }
    ) async throws -> (String, Store) {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(configFilePath)) ?? configFilePath
        let gateKey = "claude:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        let origToken = store.entry["token"] as? String ?? ""
        var working = store

        // Step 1: 續期前重讀磁碟，若 Claude.app 或前序任務已完成輪替且未過期則直接沿用
        if let fresh = try? loadStore(configFilePath: configFilePath, keyOverride: keyOverride ?? store.decKey) {
            let freshToken = fresh.entry["token"] as? String ?? ""
            let freshExpMs = number(fresh.entry["expiresAt"]) ?? 0
            if !freshToken.isEmpty,
               freshToken != origToken,
               Date(timeIntervalSince1970: freshExpMs / 1000) > Date().addingTimeInterval(120) {
                AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: configFilePath)
                return (freshToken, fresh)
            }
            working = fresh
        }

        let workingToken = working.entry["token"] as? String ?? ""
        guard let rt = working.entry["refreshToken"] as? String, !rt.isEmpty else {
            throw ProviderError.tokenExpired
        }
        let clientId = working.ccKey.split(separator: ":").first.map(String.init) ?? ""
        let (code, body) = try await postToken(
            tokenURL,
            ["User-Agent": userAgent, "Accept": "application/json"],
            ["grant_type": "refresh_token", "refresh_token": rt, "client_id": clientId]
        )

        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let at = obj["access_token"] as? String, !at.isEmpty else {
            // Step 2b: 飛行期間若 Claude.app 搶先完成輪替導致本次舊 refreshToken 回 400/401，二次重讀救援
            if (code == 400 || code == 401),
               let rescued = try? loadStore(configFilePath: configFilePath, keyOverride: keyOverride ?? working.decKey) {
                let diskToken = rescued.entry["token"] as? String ?? ""
                let diskExpMs = number(rescued.entry["expiresAt"]) ?? 0
                if !diskToken.isEmpty,
                   diskToken != workingToken,
                   Date(timeIntervalSince1970: diskExpMs / 1000) > Date().addingTimeInterval(60) {
                    AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: configFilePath)
                    return (diskToken, rescued)
                }
                throw ProviderError.tokenExpired
            }
            throw ProviderError.http(code)
        }

        // Step 3: 寫回前重讀最新根 JSON 與最新 tokenCache，僅覆寫對應 entry 與 cacheKey
        var mergedCfg = working.cfg
        var mergedTC = working.tokenCache
        var baseEntry = working.entry
        if let latestData = FileManager.default.contents(atPath: configFilePath),
           let latestCfg = try? JSONSerialization.jsonObject(with: latestData) as? [String: Any] {
            mergedCfg = latestCfg
            if let latestEnc = latestCfg[working.cacheKey] as? String,
               let latestPlain = try? Crypto.decryptElectronV10(base64Value: latestEnc, keychainPassword: working.decKey),
               let latestTC = try? JSONSerialization.jsonObject(with: latestPlain) as? [String: Any] {
                mergedTC = latestTC
                if let latestEntry = latestTC[working.ccKey] as? [String: Any] {
                    baseEntry = latestEntry
                }
            }
        }

        baseEntry["token"] = at
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty {
            baseEntry["refreshToken"] = nrt
        } else {
            baseEntry["refreshToken"] = rt
        }
        let expiresIn = number(obj["expires_in"]) ?? 28800
        baseEntry["expiresAt"] = (Date().timeIntervalSince1970 + expiresIn) * 1000
        mergedTC[working.ccKey] = baseEntry

        let plain = try JSONSerialization.data(withJSONObject: mergedTC, options: [])
        guard let encB64 = Crypto.encryptElectronV10(plaintext: plain, keychainPassword: working.decKey) else {
            throw ProviderError.decrypt("tokenCache 重新加密失敗")
        }
        mergedCfg[working.cacheKey] = encB64
        let cfgData = try JSONSerialization.data(withJSONObject: mergedCfg, options: [])
        try FileBackups.backupBeforeWrite(path: configFilePath, tag: "claude")
        try AtomicSecureFile.writePrivateData(cfgData, to: configFilePath)

        working.cfg = mergedCfg
        working.tokenCache = mergedTC
        working.entry = baseEntry
        return (at, working)
    }
```

#### E. 修改 `Sources/UsageMeter/CodexProvider.swift`（第 `37-78` 行）

修正 `jwtExpiry` 支援整數／浮點 `exp`，並升級 `refreshAndPersist` 為互斥鎖＋續期前重讀＋飛行中 400/401 救援＋寫回前根 JSON 合併＋`0o600` 原子寫入：

```swift
// Before (Sources/UsageMeter/CodexProvider.swift:37-78)
    /// 解 JWT 的 exp(秒)。
    static func jwtExpiry(_ token: String) -> Date? {
        guard let exp = jwtPayload(token)?["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
    ...
    static func refreshAndPersist(_ auth: Auth, path: String = authPath) async throws -> (String, Auth) { ... }

// After
    typealias TokenRequester = (_ url: String, _ headers: [String: String], _ body: [String: Any]) async throws -> (Int, Data)

    /// 解 JWT 的 exp(秒)，相容整數與浮點型別。
    static func jwtExpiry(_ token: String) -> Date? {
        guard let exp = number(jwtPayload(token)?["exp"]) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
    ...
    /// 用 refresh token 續期並以 0o600 原子寫回指定 canonical auth.json。
    static func refreshAndPersist(
        _ auth: Auth,
        path: String = authPath,
        postToken: TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) }
    ) async throws -> (String, Auth) {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(path)) ?? path
        let gateKey = "codex:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        let origAT = auth.tokens["access_token"] as? String ?? ""
        var working = auth

        // Step 1: 續期前重讀磁碟，避免與 codex CLI / Desktop 搶輪替單次有效 refresh_token
        if let diskAuth = try? loadAuth(path: path) {
            let diskAT = diskAuth.tokens["access_token"] as? String ?? ""
            if !diskAT.isEmpty,
               diskAT != origAT,
               let exp = jwtExpiry(diskAT),
               exp > Date().addingTimeInterval(300) {
                AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: path)
                return (diskAT, diskAuth)
            }
            working = diskAuth
        }

        let workingAT = working.tokens["access_token"] as? String ?? ""
        guard let rt = working.tokens["refresh_token"] as? String, !rt.isEmpty else {
            throw ProviderError.tokenExpired
        }
        let (code, body) = try await postToken(
            tokenURL,
            ["User-Agent": "ai-usage-meter/0.1", "Accept": "application/json"],
            [
                "client_id": clientID,
                "grant_type": "refresh_token",
                "refresh_token": rt,
                "scope": "openid profile email"
            ]
        )
        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let at = obj["access_token"] as? String, !at.isEmpty else {
            if (code == 400 || code == 401), let rescued = try? loadAuth(path: path) {
                let diskAT = rescued.tokens["access_token"] as? String ?? ""
                if !diskAT.isEmpty,
                   diskAT != workingAT,
                   let exp = jwtExpiry(diskAT),
                   exp > Date().addingTimeInterval(60) {
                    AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: path)
                    return (diskAT, rescued)
                }
                throw ProviderError.tokenExpired
            }
            throw ProviderError.http(code)
        }

        // Step 3: 寫回前重讀最新根 JSON 合併，保留外部非 token 鍵與 tokens.account_id
        var mergedRoot = working.root
        var mergedTokens = working.tokens
        if let latestData = FileManager.default.contents(atPath: path),
           let latestRoot = try? JSONSerialization.jsonObject(with: latestData) as? [String: Any] {
            mergedRoot = latestRoot
            if let latestTokens = latestRoot["tokens"] as? [String: Any] {
                mergedTokens = latestTokens
            }
        }
        mergedTokens["access_token"] = at
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty { mergedTokens["refresh_token"] = nrt }
        if let idt = obj["id_token"] as? String, !idt.isEmpty { mergedTokens["id_token"] = idt }
        mergedRoot["tokens"] = mergedTokens
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        mergedRoot["last_refresh"] = f.string(from: Date())

        let data = try JSONSerialization.data(withJSONObject: mergedRoot, options: [.prettyPrinted, .sortedKeys])
        try FileBackups.backupBeforeWrite(path: path, tag: "codex")
        try AtomicSecureFile.writePrivateData(data, to: path)
        return (at, Auth(root: mergedRoot, tokens: mergedTokens))
    }
```

#### F. 修改 `Sources/UsageMeter/GrokProvider.swift`（第 `41-129` 行）

將 `loadStore` 與 `refreshAndPersist` 支援預設參數 `filePath: String = authPath` 與 `postForm`，套用相同互斥鎖、續期前重讀、飛行中 400/401 救援、寫回前根 JSON 合併與 `AtomicSecureFile.writePrivateData`（移除原本第 `125-127` 行有時間窗的 `.atomic` + `setAttributes`）：

```swift
// Before (Sources/UsageMeter/GrokProvider.swift:41 & 90-129)
    static func loadStore() throws -> Store {
        guard let data = FileManager.default.contents(atPath: authPath), ...
    ...
    static func refreshAndPersist(_ store: Store) async throws -> Store { ... }

// After
    typealias FormRequester = (_ url: String, _ form: [String: String]) async throws -> (Int, Data)

    static func loadStore(filePath: String = authPath) throws -> Store {
        guard let data = FileManager.default.contents(atPath: filePath),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.noCredentials("~/.grok/auth.json（請先執行 grok login）")
        }
        // （其餘選擇 oidcPrefix 邏輯與第 48-71 行完全相同）
        ...
    }

    /// 用 refresh token 續期並以 0o600 原子寫回 auth.json。
    static func refreshAndPersist(
        _ store: Store,
        filePath: String = authPath,
        postForm: FormRequester = { url, form in try await Net.postForm(url, form: form) }
    ) async throws -> Store {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(filePath)) ?? filePath
        let gateKey = "grok:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        var working = store
        if let diskStore = try? loadStore(filePath: filePath),
           diskStore.scopeKey == store.scopeKey {
            if !diskStore.accessToken.isEmpty,
               diskStore.accessToken != store.accessToken,
               let exp = diskStore.expiresAt,
               exp > Date().addingTimeInterval(120) {
                AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: filePath)
                return diskStore
            }
            working = diskStore
        }

        guard let rt = working.refreshToken, !rt.isEmpty else { throw ProviderError.tokenExpired }
        let (code, body) = try await postForm(tokenURL, [
            "grant_type": "refresh_token",
            "refresh_token": rt,
            "client_id": working.clientID,
        ])
        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let at = obj["access_token"] as? String, !at.isEmpty else {
            if code == 400 || code == 401 {
                if let rescued = try? loadStore(filePath: filePath),
                   !rescued.accessToken.isEmpty,
                   rescued.accessToken != working.accessToken,
                   let exp = rescued.expiresAt,
                   exp > Date().addingTimeInterval(60) {
                    AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: filePath)
                    return rescued
                }
                throw ProviderError.tokenExpired
            }
            throw ProviderError.http(code)
        }

        var mergedRoot = working.root
        var mergedEntry = working.entry
        if let latestData = FileManager.default.contents(atPath: filePath),
           let latestRoot = try? JSONSerialization.jsonObject(with: latestData) as? [String: Any] {
            mergedRoot = latestRoot
            if let latestEntry = latestRoot[working.scopeKey] as? [String: Any] {
                mergedEntry = latestEntry
            }
        }

        mergedEntry["key"] = at
        var nextRefreshToken = working.refreshToken
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty {
            mergedEntry["refresh_token"] = nrt
            nextRefreshToken = nrt
        }
        let expiresIn = number(obj["expires_in"]) ?? 21600
        let exp = Date().addingTimeInterval(expiresIn)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        mergedEntry["expires_at"] = f.string(from: exp)
        mergedRoot[working.scopeKey] = mergedEntry

        let data = try JSONSerialization.data(withJSONObject: mergedRoot, options: [.prettyPrinted, .sortedKeys])
        try FileBackups.backupBeforeWrite(path: filePath, tag: "grok")
        try AtomicSecureFile.writePrivateData(data, to: filePath)

        working.root = mergedRoot
        working.entry = mergedEntry
        working.accessToken = at
        working.refreshToken = nextRefreshToken
        working.expiresAt = exp
        return working
    }
```

#### G. 修改 `Sources/UsageMeter/GeminiProvider.swift`（第 `33-38, 93-97, 251-265, 314-353, 403-446` 行）

將單帳號 `cachedCreds` 全數納入 `memLock` 保護，徹底消除第 `405` 行的 `cachedCreds!` 強制解包競態，並以 `KeyedAsyncMutex` 序列化同一帳號／單帳號快取續期：

```swift
// 1. 新增受 memLock 保護之單帳號快取存取器（置於第 251 行 memoryCreds 附近）：
    private static func liveMemoryCreds() -> Creds? {
        memLock.lock(); defer { memLock.unlock() }
        return cachedCreds
    }

    private static func setLiveMemoryCreds(_ creds: Creds?) {
        memLock.lock(); defer { memLock.unlock() }
        cachedCreds = creds
    }

// 2. 修改 invalidateCredsCache()（第 93-97 行）：
    private static func invalidateCredsCache() {
        setLiveMemoryCreds(nil)
        AppSupportCache.remove(credsFileName)
        Keychain.deleteGenericPassword(service: cacheKeychainService, account: cacheKeychainAccount)
    }

// 3. 修改 ensureAccountCreds(_:forceRefresh:)（第 314-320 行開頭加入序列化鎖）：
    static func ensureAccountCreds(_ account: GeminiAccount, forceRefresh: Bool = false) async throws -> Creds {
        let gateKey = "gemini:acct:\(account.accountKey)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        if !forceRefresh, let cached = memoryCreds(account.accountKey),
           let exp = cached.expiry, exp > Date().addingTimeInterval(60) {
            return cached
        }
        // （後續第 319-352 行邏輯完全保留）

// 4. 修改 ensureCreds(forceRefresh:)（第 403-446 行，消除無鎖讀寫與 cachedCreds! 強制解包）：
    static func ensureCreds(forceRefresh: Bool = false) async throws -> Creds {
        let gateKey = "gemini:__live__"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        var creds: Creds
        if let existing = liveMemoryCreds() {
            creds = existing
        } else {
            let loaded = try loadCreds()
            setLiveMemoryCreds(loaded)
            creds = loaded
        }
        let needRefresh = forceRefresh || (creds.expiry.map { $0 <= Date().addingTimeInterval(60) } ?? true)
        guard needRefresh, let rt = creds.refreshToken else { return creds }
        do {
            let (at, exp) = try await refresh(rt)
            creds.accessToken = at
            creds.expiry = exp
            setLiveMemoryCreds(creds)
            saveCredsToCache(creds)
            return creds
        } catch ProviderError.http(let code) where code == 400 || code == 401 {
            invalidateCredsCache()
            let fresh = try loadCredsFromKeychain()
            if !forceRefresh, let exp = fresh.expiry, exp > Date().addingTimeInterval(60) {
                setLiveMemoryCreds(fresh)
                saveCredsToCache(fresh)
                return fresh
            }
            if let rt2 = fresh.refreshToken {
                do {
                    let (at, exp) = try await refresh(rt2)
                    var updated = fresh
                    updated.accessToken = at
                    updated.expiry = exp
                    setLiveMemoryCreds(updated)
                    saveCredsToCache(updated)
                    return updated
                } catch {
                    if let exp = fresh.expiry, exp > Date() {
                        setLiveMemoryCreds(fresh)
                        saveCredsToCache(fresh)
                        return fresh
                    }
                    throw error
                }
            }
            setLiveMemoryCreds(fresh)
            return fresh
        }
    }
```

#### H. 啟動期歷史權限收斂掛載點（`Sources/UsageMeter/App.swift` 與 `Sources/UsageMeter/main.swift`）

- **`Sources/UsageMeter/App.swift:20`**（`applicationDidFinishLaunching` 第一行之後、`store = UsageStore()` 之前）：
  ```swift
  NSApp.setActivationPolicy(.accessory)
  AtomicSecureFile.convergeUserCredentialPermissions()
  store = UsageStore()
  ```
- **`Sources/UsageMeter/main.swift`**（於 `--refresh-claude` 第 `8` 行及 `--once` 第 `77` 行 `Task` 進入後呼叫 `AtomicSecureFile.convergeUserCredentialPermissions()`；**`--diagnose` 與 `--self-test` 分支嚴禁呼叫無參數收斂函式**）。

#### I. `--self-test` 新增離線回歸測試規格（`Sources/UsageMeter/ParserSelfTests.swift`）

在 `ParserSelfTests.run()`（第 `9-30` 行）新增以下 4 項測試呼叫與對應通過訊息（全數在 `FileManager.default.temporaryDirectory` 下獨立 `UUID` 子目錄執行，`defer` 清理，零網路、零真實家目錄存取）：

1. `try testAtomicSecureFileAndSymlinkSafety()`：
   - 驗證 `AtomicSecureFile.ensurePrivateDirectory` 建立新目錄為 `0o700`，並將預先設為 `0o755` 的目錄收緊至 `0o700`。
   - 驗證 `AtomicSecureFile.writePrivateData` 寫入新檔為 `0o600`、覆寫預先設為 `0o644` 的檔案後收緊為 `0o600`、目錄下不存在任何含 `.umtmp.` 的殘留檔。
   - 建立 `real/auth.json`（`0o644`）與符號連結 `link/auth.json -> ../real/auth.json`，對 `link/auth.json` 呼叫 `writePrivateData`：驗證 `lstat` 顯示 `link/auth.json` 仍為 `S_IFLNK`，而 `real/auth.json` 內容已更新且權限收緊為 `0o600`。
2. `try testStartupPermissionConvergenceAndBackups()`：
   - 在暫存沙盒建立模擬舊版遺留狀態：`UsageMeter/`（`0o755`）內含 `gemini-creds.json`（`0o644`）與 `.gemini-creds.json.umtmp.999.dead`；`.codex/auth.json`（`0o644`）；`.codex-work/auth.json`（`0o644`）；`Claude/config.json`（`0o644`）與 `Claude/.UsageMeterBackups`（`0o755`）。
   - 呼叫 `AtomicSecureFile.convergeUserCredentialPermissions(homeDirectory: fakeHome.path, appSupportDirectory: fakeSupport)` 與 `FileBackups.backupBeforeWrite(path: ..., tag: "claude")`：驗證所有目錄皆為 `0o700`、所有憑證與 `.bak` 檔皆為 `0o600`、殘留 `.umtmp.` 已清除。
3. `try testClaudeRefreshTOCTOUAndMerge()`（以 `Task.detached` + `DispatchSemaphore` 執行，注入 mock `postToken`）：
   - 用合成 16-byte `testKey` 與 `Crypto.encryptElectronV10` 在暫存檔建立 `0o644` 的 `config.json`（含 `"darkMode": "dark"` 與過期 `oauth:tokenCacheV2`）。
   - **子測試 1（續期前重讀跳過）**：載入 `store1` 後，先更新磁碟上 `config.json` 為未過期 `tok_external`，呼叫 `ClaudeProvider.refreshAndPersist(store1, configFilePath: ..., keyOverride: testKey, postToken: mock)`；斷言 `mock` 呼叫次數為 `0` 且回傳 `tok_external`。
   - **子測試 2（寫回前合併與 `0o600` 收緊）**：在 `mock` 閉包內模擬 `Claude.app` 同時寫入 `"mcpServers": ["fs"]` 到磁碟 `config.json`，並回傳 `(200, {"access_token":"tok_new","refresh_token":"rt_new","expires_in":3600})`；斷言寫回後 `config.json` 權限為 `0o600`，重讀 JSON 同時保有 `"darkMode": "dark"`、`"mcpServers": ["fs"]` 以及解密後的 `tok_new` / `rt_new`。
4. `try testCodexConcurrentRefreshDedupAndRescue()`：
   - **子測試 1（10 路併發續期去重）**：對同一份過期暫存 `auth.json` 同時啟動 10 個 `Task.detached` 呼叫 `CodexProvider.refreshAndPersist(initialAuth, path: tempAuthPath, postToken: mock)`（`mock` 回傳有效新 JWT）；斷言 `mock` 總共僅被呼叫 **1 次**，且 10 個任務皆拿到相同的新 JWT，磁碟 `auth.json` 權限為 `0o600`。
   - **子測試 2（飛行中 400 跨行程救援）**：`mock` 閉包內先將有效新 JWT `jwt_winner` 寫入磁碟 `auth.json`，再回傳 `(400, Data("{\"error\":\"invalid_grant\"}".utf8))`；斷言 `refreshAndPersist` 不拋錯並成功回傳 `jwt_winner`。

### 2.4 單項重現與驗收案例表（`FIX-01`）

| 案例編號 | 測試場景 | 前置與輸入條件 | 預期結果與驗收判準 |
| :--- | :--- | :--- | :--- |
| **`CASE-01`** | Codex 續期寫回權限保持 | 暫存目錄下 `auth.json` 初始權限設為 `0o644`（模擬已被舊版降級），觸發 `CodexProvider.refreshAndPersist` | 寫回後 `stat -f "%Lp"` 為 `600`；同目錄 `.UsageMeterBackups` 為 `700`，備份 `.bak` 為 `600`；目錄無 `.umtmp.` 殘留。 |
| **`CASE-02`** | Symlink 憑證檔不切斷保護 | `~/.codex/auth.json` 為指向 `dotfiles/codex-auth.json` 之 symlink，觸發 `writePrivateData` | `test -L` 確認 symlink 仍存在未被轉為一般檔；`dotfiles/codex-auth.json` 內容更新且權限為 `600`。 |
| **`CASE-03`** | 續期前外部已輪替（防搶 Token） | 載入過期 `Store` 後、呼叫 `refreshAndPersist` 前，磁碟憑證檔已更新為距到期 `> 300s` 之新 Token | `postToken` 網路請求次數 `== 0`，直接回傳磁碟新 Token。 |
| **`CASE-04`** | 飛行中外部搶先輪替（HTTP 400 救援） | `postToken` 執行期間磁碟寫入有效新 Token，且 `postToken` 回傳 HTTP `400` | `refreshAndPersist` 二次重讀磁碟救援成功，回傳新 Token，不拋出 `tokenExpired`。 |
| **`CASE-05`** | Claude 設定檔寫回前根 JSON 合併 | `Claude/config.json` 於網路等待期間新增 `"mcpServers"` 與 `"windowBounds"` 欄位 | 續期寫回後重讀 `config.json`，新舊非 Token 欄位 100% 保留，`oauth:tokenCacheV2` 成功解密出新 Token。 |
| **`CASE-06`** | 同行程 10 路併發續期鎖定 | 10 個並行 `Task` 對同一過期 `auth.json` 同時呼叫 `refreshAndPersist` | `KeyedAsyncMutex` 序列化執行，`postToken` 僅執行 `1` 次，後 9 次由重讀直接命中。 |
| **`CASE-07`** | 啟動期舊版寬鬆權限自動收斂 | 沙盒內預建 `0o755` 之 `UsageMeter/` 與 `0o644` 之 `gemini-creds.json`、`auth.json` | 呼叫 `convergeUserCredentialPermissions` 後目錄全數變為 `700`、檔案全數變為 `600`。 |
| **`CASE-08`** | `--diagnose` 唯讀不變量 | 在含 `0o644` 測試檔環境執行 `UsageMeter --diagnose` | 僅輸出診斷文字，不發起網路請求、不改動任何檔案內容、mtime 或權限。 |

---

## 第 3 節：`FIX-02`（對應 `OPT-02`）CI/CD 發版防線、`appcast` 推送重試與最小權限規格

### 3.1 已確認根因與完整影響路徑

1. **`.github/workflows/release.yml` 缺少測試防線與存在多處管線脆弱點**：
   - 第 `94-101` 行（`Package DMG`）：推送 `v*` tag 後直接執行 `./make-dmg.sh`，全程未執行 `swift run -c release UsageMeter --self-test`（與 `README.md:63` 宣稱不符）。一旦含有 Parser 或 AppKit 排版崩潰回歸的 commit 被打上 tag，CI 會照常發布損壞的 DMG 並將更新推播至 `main` 的 `appcast/appcast.xml`。
   - 第 `59-66` 行（`Provide Secrets.swift`）：直接用雙引號 `echo "    static let geminiClientSecret = \"${GEMINI_CLIENT_SECRET}\""` 拼接 Swift 原始碼，若 Secret 含引號、反斜線或換行字元即破壞編譯。
   - 第 `73-93` 行（`Import Apple certificate`）：第 `91` 行 `security list-keychain -d user -s "$KEYCHAIN_PATH"` 覆蓋掉原本的 `login.keychain-db` 搜尋鏈，且**漏掉 `security set-key-partition-list -S apple-tool:,apple:,codesign: ...`**——【待正式機確認：啟用 Developer ID 簽章 Secrets 時】無頭 macOS Runner 上的 `codesign` 將因等待 GUI 鑰匙圈授權視窗而永久卡死至逾時。
   - 第 `102-123` 行（`Notarize`）：僅檢查 `APPLE_API_KEY_*`，未檢查 `APPLE_CODESIGN_IDENTITY` 是否非空；若誤設 API Key 但未設簽章身分，會將自簽／ad-hoc DMG 送交公證導致必然失敗。
   - 第 `133-134` 行（`Generate appcast`）：在工作區建立 `secrets/sparkle_ed_private.key` 且未設 `chmod 600`。
   - 第 `169-188` 行（`Commit appcast to main`）：單次 `git checkout -B appcast-bot origin/main` 後直接 `git push origin HEAD:main`，若建置與公證等待期間 `main` 有新提交即以 `non-fast-forward` 失敗，造成 GitHub Release 已上架但 `appcast.xml` 未更新的半殘發版狀態；且未檢查遠端 `appcast.xml` 現有 `sparkle:version`，若重跑舊 tag 可能把 `appcast.xml` 倒退回舊版號。
2. **`.github/workflows/build.yml` 權限過寬與重複觸發**：
   - 第 `6-7` 行：設定 `tags: ["v*"]`，與 `release.yml` 重複啟動雙倍 macOS Runner 卻互不阻斷。
   - 第 `10-11` 行：宣告 `permissions: contents: write`，違反 GitHub Actions 最小權限原則。

### 3.2 狀態契約與不變量矩陣（Invariants & State Matrix）

| 觸發事件與條件 | 執行 Workflow | `permissions` | 關鍵階段行為與阻斷契約 |
| :--- | :---: | :---: | :--- |
| **PR 或推送至 `main`** | `build.yml` | `contents: read` | 植入範本 `Secrets.swift` → Debug 建置與 `--self-test` → Release 建置與 `--self-test`。無任何遠端寫入權限。 |
| **`workflow_dispatch` 手動乾跑** | `release.yml` | `contents: write` | 計算 `-dev` 版號 → 強制通過 `swift run -c release UsageMeter --self-test` → 打包 DMG →（可選）公證 → 產出強制簽章之 `appcast.xml` → 僅上傳 Actions Artifact，**絕不**建立 GitHub Release、**絕不**修改 `main`。 |
| **推送 `v*` Tag（`--self-test` 失敗）** | `release.yml` | `contents: write` | 在 `Run self-tests (release)` 步驟立即以非 0 退出碼中止；後續 `Package DMG`、`Notarize`、`Publish GitHub Release`、`Commit appcast to main` 全數不執行。 |
| **推送 `v*` Tag（公證期間 `origin/main` 有新提交）** | `release.yml` | `contents: write` | `Commit appcast to main` 進入最多 4 次重試迴圈：首次 `git push` 遭拒時執行 `git pull --rebase -X theirs origin main`（若 `appcast.xml` 本身衝突則 abort rebase、重新基於最新 `origin/main` 套用新 `appcast.xml`），退避後重推直至成功。 |
| **重跑歷史舊版 `v*` Tag** | `release.yml` | `contents: write` | 推送前比對遠端 `origin/main:appcast/appcast.xml` 既有最高 `sparkle:version`：若當前 `BUILD_NUMBER < REMOTE_BUILD`，跳過覆寫 `main` 的 `appcast.xml` 並輸出警告，防止線上自動更新版本倒退。 |

### 3.3 精確程式碼級修改規格（Code-Level Blueprint）

#### A. 修改 `.github/workflows/build.yml`（完整檔案規格）

```yaml
name: Build

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

concurrency:
  group: build-${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  build:
    name: swift build (macOS)
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4

      # 真正的 Secrets.swift 不進版控(見 .gitignore);CI 用範本補一份佔位值即可編譯。
      - name: Provide placeholder Secrets.swift
        run: cp Secrets.example.swift Sources/UsageMeter/Secrets.swift

      - name: Build (debug)
        run: swift build

      # parsers + secure file I/O + popover layout 回歸
      - name: Self-tests (debug)
        run: swift run UsageMeter --self-test

      - name: Build (release)
        run: swift build -c release

      - name: Self-tests (release binary)
        run: swift run -c release UsageMeter --self-test

  # Tag 發版統一由 .github/workflows/release.yml 負責(含強制 --self-test、Sparkle appcast 與可選公證)。
```

#### B. 修改 `.github/workflows/release.yml`（完整檔案規格）

重點設計：設定 Job 層級 `SCRATCH: .build`，使 `swift run -c release UsageMeter --self-test`、`./make-dmg.sh`（內部 `package.sh`）與 `./scripts/generate-appcast.sh` 共用同一個 `.build` 產物目錄，既逐字滿足 `swift run -c release UsageMeter --self-test` 硬性防線，又避免在 CI 重複下載與重複編譯兩次 Release 二進位檔。

```yaml
# Release: self-test → package DMG → optional notarize → signed appcast → GitHub Release
#
# Triggers:
#   push tag v*        — full release (publish GitHub Release + commit appcast to main)
#   workflow_dispatch  — dry run: self-test + build DMG + signed appcast, upload artifact only

name: Release

on:
  push:
    tags:
      - "v*"
  workflow_dispatch:

permissions:
  contents: write

concurrency:
  group: release-pipeline
  cancel-in-progress: false

jobs:
  release:
    name: test + package + publish
    runs-on: macos-latest
    env:
      # CI 工作區位於本機高速磁碟，統一使用 .build 讓 --self-test、package.sh 與 generate-appcast.sh 共用單次編譯產物
      SCRATCH: .build
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Compute version + build number
        run: |
          set -euo pipefail
          if [ "${GITHUB_REF_TYPE}" = "tag" ]; then
            VERSION="${GITHUB_REF_NAME#v}"
          else
            VERSION="$(git describe --tags --abbrev=0 | sed 's/^v//')-dev"
          fi
          BUILD_NUMBER="$(git rev-list --count HEAD)"
          echo "VERSION=${VERSION}" >> "$GITHUB_ENV"
          echo "BUILD_NUMBER=${BUILD_NUMBER}" >> "$GITHUB_ENV"
          echo "version=${VERSION} build=${BUILD_NUMBER}"

      - name: Provide Secrets.swift
        env:
          GEMINI_CLIENT_ID: ${{ secrets.GEMINI_CLIENT_ID }}
          GEMINI_CLIENT_SECRET: ${{ secrets.GEMINI_CLIENT_SECRET }}
        run: |
          set -euo pipefail
          if [ -n "${GEMINI_CLIENT_ID:-}" ] && [ -n "${GEMINI_CLIENT_SECRET:-}" ]; then
            python3 - <<'PY'
          import json, os, pathlib
          cid = json.dumps(os.environ["GEMINI_CLIENT_ID"])
          csec = json.dumps(os.environ["GEMINI_CLIENT_SECRET"])
          content = (
              "import Foundation\n"
              "enum Secrets {\n"
              f"    static let geminiClientID = {cid}\n"
              f"    static let geminiClientSecret = {csec}\n"
              "}\n"
          )
          pathlib.Path("Sources/UsageMeter/Secrets.swift").write_text(content, encoding="utf-8")
          PY
            echo "Injected Gemini OAuth client from secrets"
          else
            cp Secrets.example.swift Sources/UsageMeter/Secrets.swift
            echo "WARNING: Gemini secrets missing; using example placeholders"
          fi

      - name: Build & run self-tests (release gate)
        run: |
          set -euo pipefail
          swift build -c release
          swift run -c release UsageMeter --self-test

      - name: Import Apple certificate (optional)
        env:
          BUILD_CERTIFICATE_BASE64: ${{ secrets.BUILD_CERTIFICATE_BASE64 }}
          P12_PASSWORD: ${{ secrets.P12_PASSWORD }}
          KEYCHAIN_PASSWORD: ${{ secrets.KEYCHAIN_PASSWORD }}
        run: |
          set -euo pipefail
          if [ -z "${BUILD_CERTIFICATE_BASE64:-}" ]; then
            echo "No BUILD_CERTIFICATE_BASE64 — skip Developer ID import"
            exit 0
          fi
          CERT_PATH="$RUNNER_TEMP/build_certificate.p12"
          KEYCHAIN_PATH="$RUNNER_TEMP/app-signing.keychain-db"
          KC_PASS="${KEYCHAIN_PASSWORD:-ci}"
          echo -n "$BUILD_CERTIFICATE_BASE64" | base64 --decode -o "$CERT_PATH"
          security create-keychain -p "$KC_PASS" "$KEYCHAIN_PATH"
          security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
          security unlock-keychain -p "$KC_PASS" "$KEYCHAIN_PATH"
          security import "$CERT_PATH" -P "${P12_PASSWORD:-}" -A -t cert -f pkcs12 -k "$KEYCHAIN_PATH"
          security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KEYCHAIN_PATH"
          security list-keychain -d user -s "$KEYCHAIN_PATH" login.keychain-db
          rm -f "$CERT_PATH"
          security find-identity -v -p codesigning

      - name: Package DMG
        env:
          APPLE_CODESIGN_IDENTITY: ${{ secrets.APPLE_CODESIGN_IDENTITY }}
        run: |
          set -euo pipefail
          ./make-dmg.sh
          ls -la "UsageMeter-${VERSION}.dmg"

      - name: Notarize (optional)
        env:
          APPLE_CODESIGN_IDENTITY: ${{ secrets.APPLE_CODESIGN_IDENTITY }}
          APPLE_API_KEY_BASE64: ${{ secrets.APPLE_API_KEY_BASE64 }}
          APPLE_API_KEY_ID: ${{ secrets.APPLE_API_KEY_ID }}
          APPLE_API_ISSUER: ${{ secrets.APPLE_API_ISSUER }}
        run: |
          set -euo pipefail
          if [ -z "${APPLE_CODESIGN_IDENTITY:-}" ] || [ -z "${APPLE_API_KEY_BASE64:-}" ] || [ -z "${APPLE_API_KEY_ID:-}" ] || [ -z "${APPLE_API_ISSUER:-}" ]; then
            echo "Developer ID or Notarization secrets missing — skip notarization"
            exit 0
          fi
          KEY_PATH="$RUNNER_TEMP/AuthKey.p8"
          trap 'rm -f "$KEY_PATH"' EXIT
          (umask 077 && echo -n "$APPLE_API_KEY_BASE64" | base64 --decode -o "$KEY_PATH")
          DMG="UsageMeter-${VERSION}.dmg"
          APPLE_API_KEY_PATH="$KEY_PATH" ./scripts/notarize.sh "$DMG"

      - name: Generate appcast (signed; hard-fails without key)
        env:
          SPARKLE_PRIVATE_KEY: ${{ secrets.SPARKLE_PRIVATE_KEY }}
        run: |
          set -euo pipefail
          if [ -z "${SPARKLE_PRIVATE_KEY:-}" ]; then
            echo "::error::SPARKLE_PRIVATE_KEY secret is not set — refusing to publish an unsigned appcast"
            exit 1
          fi
          KEY_FILE="$RUNNER_TEMP/sparkle_ed_private.key"
          trap 'rm -f "$KEY_FILE"' EXIT
          (umask 077 && printf '%s\n' "${SPARKLE_PRIVATE_KEY%$'\n'}" > "$KEY_FILE")
          DMG="UsageMeter-${VERSION}.dmg"
          SPARKLE_PRIVATE_KEY_FILE="$KEY_FILE" REQUIRE_ED_SIGNATURE=1 ./scripts/generate-appcast.sh "$DMG"
          grep -Eq 'sparkle:edSignature="[A-Za-z0-9+/=]{40,}"' appcast/appcast.xml
          grep -Eq "sparkle:version=\"${BUILD_NUMBER}\"|<sparkle:version>${BUILD_NUMBER}</sparkle:version>" appcast/appcast.xml
          grep -Fq "UsageMeter-${VERSION}.dmg" appcast/appcast.xml
          grep -Fq "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" appcast/appcast.xml
          echo "appcast OK: version ${VERSION}, build ${BUILD_NUMBER}, signed"

      - name: Upload artifact
        uses: actions/upload-artifact@v4
        with:
          name: UsageMeter-${{ github.ref_name }}
          path: |
            UsageMeter-${{ env.VERSION }}.dmg
            appcast/appcast.xml
          if-no-files-found: error

      - name: Publish GitHub Release
        if: github.ref_type == 'tag'
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          set -euo pipefail
          DMG="UsageMeter-${VERSION}.dmg"
          NOTES="See CHANGELOG.md. Gatekeeper: Privacy & Security → Open Anyway until notarized."
          FILES=("$DMG" appcast/appcast.xml)
          if gh release view "$GITHUB_REF_NAME" >/dev/null 2>&1; then
            gh release upload "$GITHUB_REF_NAME" "${FILES[@]}" --clobber
          else
            gh release create "$GITHUB_REF_NAME" "${FILES[@]}" --title "UsageMeter $GITHUB_REF_NAME" --notes "$NOTES"
          fi

      - name: Commit appcast to main
        if: github.ref_type == 'tag'
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          set -euo pipefail
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          NEW_APPCAST="$RUNNER_TEMP/appcast-new.xml"
          cp appcast/appcast.xml "$NEW_APPCAST"

          git fetch origin main
          git checkout -B appcast-bot origin/main

          # 單調遞增保護：防止重跑歷史舊 tag 將線上 appcast 倒退回較小 build 號
          REMOTE_BUILD="$(python3 -c 'import pathlib, re; p = pathlib.Path("appcast/appcast.xml"); nums = [int(m) for m in re.findall(r"(?:<sparkle:version>|sparkle:version=\")(\d+)", p.read_text(encoding="utf-8", errors="ignore"))] if p.exists() else []; print(max(nums) if nums else 0)')"
          if [ "${BUILD_NUMBER}" -lt "${REMOTE_BUILD}" ]; then
            echo "::warning::Remote appcast build (${REMOTE_BUILD}) is newer than current build (${BUILD_NUMBER}); skipping main appcast overwrite."
            exit 0
          fi

          mkdir -p appcast
          cp "$NEW_APPCAST" appcast/appcast.xml
          git add appcast/appcast.xml
          if git diff --staged --quiet; then
            echo "appcast unchanged"
            exit 0
          fi
          git commit -m "chore: update Sparkle appcast for ${GITHUB_REF_NAME}"

          PUSHED=0
          for attempt in 1 2 3 4; do
            if git push origin HEAD:main; then
              PUSHED=1
              break
            fi
            echo "Push rejected (attempt ${attempt}/4); rebasing onto latest origin/main…"
            sleep $((attempt * 2))
            if ! git pull --rebase -X theirs origin main; then
              git rebase --abort || true
              git fetch origin main
              git reset --hard origin/main
              mkdir -p appcast
              cp "$NEW_APPCAST" appcast/appcast.xml
              git add appcast/appcast.xml
              if git diff --staged --quiet; then
                PUSHED=1
                break
              fi
              git commit -m "chore: update Sparkle appcast for ${GITHUB_REF_NAME}"
            fi
          done

          if [ "$PUSHED" -ne 1 ]; then
            echo "::error::Failed to push appcast/appcast.xml to main after 4 attempts"
            exit 1
          fi
```

### 3.4 單項重現與驗收案例表（`FIX-02`）

| 案例編號 | 測試場景 | 前置與輸入條件 | 預期結果與驗收判準 |
| :--- | :--- | :--- | :--- |
| **`CASE-09`** | `build.yml` 最小權限與觸發範圍校驗 | 檢視 `.github/workflows/build.yml` AST / YAML 結構 | `permissions.contents == "read"`；`on.push` 僅含 `branches: [main]`，不含 `tags`。 |
| **`CASE-10`** | 發版前 `--self-test` 失敗硬阻斷 | 模擬任一 `ParserSelfTests` 斷言失敗並執行 `release.yml` 測試步驟 | `Build & run self-tests (release gate)` 以退出碼 `1` 失敗，不產出 `.dmg`、不建立 Release。 |
| **`CASE-11`** | `Secrets.swift` 特殊字元注入防護 | `GEMINI_CLIENT_SECRET` 含雙引號 `"` 或反斜線 `\` 時執行 `Provide Secrets.swift` | 產出合法 Swift 字串字面值並通過 `swift build -c release`，且日誌不洩漏明文 Secret。 |
| **`CASE-12`** | Sparkle 私鑰零工作區落地 | 執行 `release.yml` 之 `Generate appcast` 步驟 | 私鑰僅寫於 `$RUNNER_TEMP/sparkle_ed_private.key`（`0600`）並於步驟結束刪除，工作區不產生 `secrets/`。 |
| **`CASE-13`** | 遠端 `main` 領先提交時自動 Rebase 重推 | 本地模擬兩個 Git clone：Clone A 先在 `appcast-bot` 提交 `appcast.xml`，Clone B 先推送一筆 `README.md` 更新至 bare remote `main`，Clone A 執行重試腳本 | 第一次 `git push` 失敗後，`git pull --rebase -X theirs origin main` 自動重定基底並於第二次 `git push` 成功，兩筆 commit 線性保留。 |
| **`CASE-14`** | 舊版 Tag 重跑防倒退守衛 | 遠端 `main` 的 `appcast.xml` 已是 `<sparkle:version>50</sparkle:version>`，重跑 `BUILD_NUMBER=41` 的歷史工作流程 | 偵測 `41 < 50`，輸出 `::warning::` 並以 `exit 0` 跳過覆寫 `main`。 |

---

## 第 4 節：`FIX-03`（對應 `OPT-03` + `OPT-05`）Sparkle 2 由內而外標準簽章、單次建置公證與 Appcast 完整性規格

### 4.1 已確認根因與完整影響路徑

1. **`package.sh` 的 `--deep` 與靜默降級 `||` fallback（第 `89-106` 行）**：
   - 第 `92-99` 行：設定 `CODESIGN_ARGS=(--force --deep --options runtime --timestamp --sign "$APPLE_CODESIGN_IDENTITY")`，若提供 `ENTITLEMENTS_FILE` 亦附加至 `CODESIGN_ARGS`，隨後對 `Sparkle.framework` 與 `UsageMeter.app` 執行 `codesign --deep`。
   - **實測二進位證據**：直接檢視專案 `.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework`（Sparkle `2.9.4`）內部原始簽章與 entitlements：
     - `Versions/B/XPCServices/Installer.xpc`（`org.sparkle-project.InstallerLauncher`）：`flags=0x10002(adhoc,runtime)`，entitlements 為空 `<dict/>`。
     - `Versions/B/XPCServices/Downloader.xpc`（`org.sparkle-project.DownloaderService`）：`flags=0x10002(adhoc,runtime)`，entitlements 為 `<dict/>`（若未來啟用沙盒下載服務則攜帶專屬網路權限）。
     - `Versions/B/Autoupdate`（純 Mach-O universal 執行檔，無內嵌 `__info_plist`）：原始 ad-hoc 建置帶 `<key>com.apple.application-identifier</key><string>org.sparkle-project.Sparkle.Autoupdate</string>`。
     - `Versions/B/Updater.app`（`org.sparkle-project.Sparkle.Updater`）：`flags=0x10002(adhoc,runtime)`，entitlements 為空 `<dict/>`。
   - **雙重致命風險**：
     1. 使用 `--deep` 搭配宿主 `--entitlements` 時，會把主程式 `UsageMeter.app` 的 entitlements 強行灌入 `Installer.xpc`、`Downloader.xpc`、`Autoupdate` 與 `Updater.app`；而若對 `Autoupdate` 誤加 `--preserve-metadata=entitlements` 並以 `Developer ID Application` 簽章，依 Apple TN3125 規範，`com.apple.application-identifier`（無團隊前綴且無 Provisioning Profile 背書）在 Developer ID 下屬於受限權限（Restricted Entitlement），macOS 15 AMFI 會在啟動背景更新器時以 `EXC_CRASH (SIGKILL - Unsatisfied Entitlements)` 直接斬殺行程。
     2. 第 `97-98` 行的 `|| codesign --force --deep --sign "$APPLE_CODESIGN_IDENTITY"` 一旦遇上 Apple Timestamp Server 瞬斷，會靜默退回無 `--options runtime` 與無 `--timestamp` 的簽章並回傳 `exit 0`；【待正式機確認：啟用 Apple `notarytool` 公證時】該產物送審將 100% 遭 Apple 拒絕。
   - **Google Drive 擴充屬性風險**：`package.sh:3` 註明專案可能位於雲端同步目錄，`Assets/AppIcon.icns` 等資源若帶有 `com.apple.FinderInfo` 或雲端同步 xattr，未先執行 `xattr -cr "$APP"` 即簽章易觸發 `codesign --strict` 的 `detritus not allowed` 錯誤。
2. **`make-dmg.sh` 與 `scripts/notarize.sh` 雙重編譯及漏簽外層 DMG**：
   - `scripts/notarize.sh`（第 `12-36` 行）：先要求傳入已存在的 `<UsageMeter-x.y.z.dmg>`（第 `17` 行），卻完全忽略該檔案，於第 `30` 行執行 `./package.sh`（第 1 次完整編譯＋簽章），第 `35` 行再執行 `./make-dmg.sh`——而 `make-dmg.sh` 第 `20` 行無條件再次執行 `./package.sh`（第 2 次完整編譯＋簽章），且遲至第 `39-70` 行才檢查 `notarytool` 認證是否齊全。
   - `make-dmg.sh`（第 `24-31` 行）：使用 `cp -R "$APP" "$STAGE/"`（應改用明確保留所有符號連結與屬性的 `cp -a`），未使用 `trap` 清理 `$STAGE`，且即使設定了 `APPLE_CODESIGN_IDENTITY` 亦未對產出的 `.dmg` 執行外層 `codesign`。
3. **`scripts/generate-appcast.sh` 暫存污染、繞過強制驗簽與主／備欄位落差**：
   - 第 `41-58` 行：固定在版控樹內建立 `appcast/_staging` 並複製 `.dmg`，第 `57` 行直接 `exit 0` 未刪除目錄（且 `.gitignore` 未忽略 `appcast/_staging/`，導致目前工作區殘留 `?? appcast/_staging/`）。
   - 第 `50-58` 行 vs 第 `122-128` 行：`"$GEN_APPCAST" ... || true` 吞掉錯誤碼，且第 `57` 行提前 `exit 0` 繞過檔尾的 `REQUIRE_ED_SIGNATURE=1` 檢查；而手寫 fallback（第 `95-128` 行）更先覆寫損壞的 `$OUT` 才 `exit 1`。
   - 第 `50` 行與第 `95-119` 行：主路徑未傳入 `--download-url-prefix` 與 `--full-release-notes-url`（導致 `appcast/appcast.xml` 無更新說明連結）；手寫 fallback 漏寫 `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`。

### 4.2 狀態契約與簽章／公證矩陣（Invariants & Signing Matrix）

#### A. Sparkle 2 六階段由內而外（Inside-Out）簽章參數與 Entitlements 邊界表

簽章順序**必須嚴格由編號 1 至 6 依序執行**，全程**嚴禁使用 `--deep` 簽章旗標**（僅最後驗證步驟使用 `codesign --verify --deep --strict`）：

| 順序 | 簽章目標路徑（相對於工作區） | 內嵌識別碼（Identifier） | Developer ID 模式參數（`APPLE_CODESIGN_IDENTITY` 非空） | 本機穩定自簽模式參數（`UsageMeter Self-Signed`） | 本機 Ad-hoc 模式參數（`-`） | Entitlements 邊界規範 |
| :---: | :--- | :--- | :--- | :--- | :--- | :--- |
| **1** | `UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc` | `org.sparkle-project.InstallerLauncher` | `--force --options runtime --timestamp --sign "$ID"` | `--force --timestamp=none --sign "UsageMeter Self-Signed"` | `--force --sign -` | **不傳 `--entitlements`**、不傳 `--preserve-metadata`（保持空 entitlements）。 |
| **2** | `UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc` | `org.sparkle-project.DownloaderService` | `--force --options runtime --timestamp --preserve-metadata=entitlements --sign "$ID"` | `--force --timestamp=none --preserve-metadata=entitlements --sign "UsageMeter Self-Signed"` | `--force --preserve-metadata=entitlements --sign -` | **加上 `--preserve-metadata=entitlements`**（依 Sparkle 2 官方規範保留其原生沙盒／網路宣告，絕不混入宿主 entitlements）。 |
| **3** | `UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate` | Mach-O 預設識別碼 | `--force --options runtime --timestamp --sign "$ID"` | `--force --timestamp=none --sign "UsageMeter Self-Signed"` | `--force --sign -` | **嚴禁傳 `--preserve-metadata=entitlements` 或宿主 `--entitlements`**：主動清除 Xcode ad-hoc 留下的無團隊前綴 `com.apple.application-identifier`，防範 Developer ID 下觸發 AMFI `SIGKILL`。 |
| **4** | `UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app` | `org.sparkle-project.Sparkle.Updater` | `--force --options runtime --timestamp --sign "$ID"` | `--force --timestamp=none --sign "UsageMeter Self-Signed"` | `--force --sign -` | **不傳 `--entitlements`**（保持空 entitlements）。 |
| **5** | `UsageMeter.app/Contents/Frameworks/Sparkle.framework` | `org.sparkle-project.Sparkle` | `--force --options runtime --timestamp --sign "$ID"` | `--force --timestamp=none --sign "UsageMeter Self-Signed"` | `--force --sign -` | **不傳 `--entitlements`**；封存 `Versions/B` 與所有框架頂層符號連結。 |
| **6** | `UsageMeter.app` | `com.mike.usagemeter` | `--force --options runtime --timestamp [--entitlements "$ENTITLEMENTS_FILE"] --sign "$ID"` | `--force --timestamp=none [--entitlements "$ENTITLEMENTS_FILE"] --sign "UsageMeter Self-Signed"` | `--force --sign - [--entitlements "$ENTITLEMENTS_FILE"]` | **`ENTITLEMENTS_FILE` 唯一允許套用處**（若變數非空且檔案存在才傳入；若變數非空但檔案不存在則立即報錯 `exit 1`）。 |
| **7** | `UsageMeter-<VER>.dmg`（於 `make-dmg.sh` 產出後） | `com.mike.usagemeter.dmg` | `--force --timestamp --identifier "com.mike.usagemeter.dmg" --sign "$ID"` | 不簽外層 DMG | 不簽外層 DMG | 磁碟映像檔不適用 `--options runtime` 或 `--entitlements`；簽妥後再同步複製至 `UsageMeter.dmg`。 |

#### B. 打包、公證與 Appcast 管線狀態轉換契約

```mermaid
flowchart LR
    A["package.sh<br/>單次 swift build + xattr -cr<br/>+ 6 步由內而外簽章 + strict 驗證"] --> B["make-dmg.sh<br/>支援 SKIP_PACKAGE=1<br/>cp -a 保留 symlink + 外層 DMG 簽章"]
    B --> C["scripts/notarize.sh<br/>前置檢查憑證 + 偵測已簽 DMG 免重編<br/>notarytool --wait + stapler + spctl"]
    C --> D["scripts/generate-appcast.sh<br/>mktemp -d 暫存 + 統一驗簽 Gate<br/>通過 edSignature/arm64/xmllint 才寫出"]
```

### 4.3 精確程式碼級修改規格（Code-Level Blueprint）

#### A. 修改 `package.sh`（第 `54-110` 行）

1. 第 `55` 行改用 `cp -a "$FRAMEWORK" "$APP/Contents/Frameworks/"` 完整保留框架 symlink 結構。
2. 於簽章前執行 `xattr -cr "$APP"` 清除雲端同步目錄可能附著的擴充屬性。
3. 將第 `85-106` 行替換為嚴格無 fallback 的六階段由內而外簽章與 `--verify --deep --strict` 驗證：

```bash
# Before (package.sh:54-61 & 85-107)
cp -R "$FRAMEWORK" "$APP/Contents/Frameworks/"
...
if [ -n "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  ...
  codesign "${CODESIGN_ARGS[@]}" "$APP/Contents/Frameworks/Sparkle.framework" || \
    codesign --force --deep --sign "$APPLE_CODESIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"
  codesign "${CODESIGN_ARGS[@]}" "$APP"
elif ...

# After (package.sh:54-61 & 85-末尾)
# 嵌入 Sparkle(必須在 codesign 前;用 cp -a 保留 Versions/Current 等所有符號連結)
cp -a "$FRAMEWORK" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/UsageMeter" 2>/dev/null || true

# strip 符號(在簽章前做;簽章會封存二進位,事後改動會失效)。
strip -rSTx "$APP/Contents/MacOS/UsageMeter" || true

# Info.plist 寫入區塊（維持原第 62-83 行不變）
...

# 清除雲端同步目錄(如 Google Drive / Finder)可能附著的 extended attributes,避免 codesign --strict / notarytool 報 detritus 錯誤
xattr -cr "$APP"

SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
APP_ENTITLEMENTS_ARGS=()
if [ -n "${ENTITLEMENTS_FILE:-}" ]; then
  if [ ! -f "$ENTITLEMENTS_FILE" ]; then
    echo "✗ ENTITLEMENTS_FILE 指定之檔案不存在: $ENTITLEMENTS_FILE" >&2
    exit 1
  fi
  APP_ENTITLEMENTS_ARGS=(--entitlements "$ENTITLEMENTS_FILE")
fi

# Sparkle 2 標準由內而外(Inside-Out)簽章函式 — 嚴禁使用 --deep 與靜默降級 fallback
sign_inside_out() {
  local identity="$1"
  shift
  local common_flags=("$@")

  if [ -d "$SPARKLE/Versions/B/XPCServices/Installer.xpc" ]; then
    codesign --force "${common_flags[@]}" --sign "$identity" \
      "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
  fi
  if [ -d "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" ]; then
    codesign --force "${common_flags[@]}" --preserve-metadata=entitlements --sign "$identity" \
      "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
  fi
  if [ -f "$SPARKLE/Versions/B/Autoupdate" ]; then
    codesign --force "${common_flags[@]}" --sign "$identity" \
      "$SPARKLE/Versions/B/Autoupdate"
  fi
  if [ -d "$SPARKLE/Versions/B/Updater.app" ]; then
    codesign --force "${common_flags[@]}" --sign "$identity" \
      "$SPARKLE/Versions/B/Updater.app"
  fi
  codesign --force "${common_flags[@]}" --sign "$identity" "$SPARKLE"
  codesign --force "${common_flags[@]}" ${APP_ENTITLEMENTS_ARGS[@]+"${APP_ENTITLEMENTS_ARGS[@]}"} \
    --sign "$identity" "$APP"
}

if [ -n "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  echo "▶ Developer ID 由內而外簽章: $APPLE_CODESIGN_IDENTITY"
  sign_inside_out "$APPLE_CODESIGN_IDENTITY" --options runtime --timestamp
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "UsageMeter Self-Signed"; then
  echo "▶ 用穩定身分由內而外簽章: UsageMeter Self-Signed"
  sign_inside_out "UsageMeter Self-Signed" --timestamp=none
else
  echo "▶ ad-hoc 由內而外簽章(執行 ./setup-signing.sh 或設 APPLE_CODESIGN_IDENTITY 可改善)…"
  sign_inside_out "-"
fi

echo "▶ 驗證巢狀簽章完整性…"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "✓ 完成:$(pwd)/$APP"
echo "  啟動:open \"$APP\"   (或拖到 /Applications)"
echo "  Sparkle feed: $SU_FEED_URL"
```

#### B. 修改 `make-dmg.sh`（完整檔案規格）

```bash
#!/bin/bash
# 把 UsageMeter.app 包成可分享的 DMG；支援 SKIP_PACKAGE=1 與 Developer ID 外層簽章。
set -euo pipefail
cd "$(dirname "$0")"

APP="UsageMeter.app"

if [ "${SKIP_PACKAGE:-0}" = "1" ]; then
  if [ ! -d "$APP" ] || [ ! -x "$APP/Contents/MacOS/UsageMeter" ]; then
    echo "✗ SKIP_PACKAGE=1 但找不到有效的 $APP — 請先執行 ./package.sh" >&2
    exit 1
  fi
  if [ -z "${VERSION:-}" ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  fi
else
  if [ -z "${VERSION:-}" ]; then
    if git describe --tags --abbrev=0 >/dev/null 2>&1; then
      VERSION="$(git describe --tags --abbrev=0 | sed 's/^v//')"
    else
      VERSION="0.1"
    fi
  fi
  export VERSION
  ./package.sh
fi

export VERSION
DMG="${DMG_NAME:-UsageMeter-$VERSION.dmg}"
LATEST_DMG="UsageMeter.dmg"
VOL="UsageMeter $VERSION"

echo "▶ 製作 DMG ($DMG)…"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT INT TERM

# 必須用 cp -a 保留 Sparkle.framework 內部符號連結，否則巢狀簽章封存會失效
cp -a "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "$VOL" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

if [ -n "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  echo "▶ Developer ID 簽署外層 DMG: $DMG"
  codesign --force --timestamp \
    --identifier "com.mike.usagemeter.dmg" \
    --sign "$APPLE_CODESIGN_IDENTITY" "$DMG"
  codesign --verify --verbose=2 "$DMG"
fi

if [ "$DMG" != "$LATEST_DMG" ]; then
  cp -f "$DMG" "$LATEST_DMG"
fi

echo "✓ 完成:$(pwd)/$DMG  ($(du -h "$DMG" | cut -f1))"
if [ "$DMG" != "$LATEST_DMG" ]; then
  echo "  也已更新:$(pwd)/$LATEST_DMG"
fi
echo
echo "── 給對方的安裝說明 ──"
echo "1. 打開 UsageMeter.dmg,把 UsageMeter 拖到 Applications。"
echo "2. 第一次開啟被 Gatekeeper 擋時(未公證 app):"
echo "   macOS 15:系統設定 → 隱私權與安全性 → 捲到底「仍要打開」。"
echo "   或終端機執行:xattr -dr com.apple.quarantine /Applications/UsageMeter.app"
echo "3. 首次讀取各家用量時,Keychain 會詢問存取權限,按「一律允許」。"
echo "※ 此 app 為 arm64(Apple Silicon)。Intel Mac 需另做 universal binary。"
```

#### C. 修改 `scripts/notarize.sh`（完整檔案規格）

消除雙重編譯：先驗證簽章身分與 `notarytool` 憑證；若呼叫端已傳入符合 Developer ID + Hardened Runtime 簽章的 DMG（例如依 `docs/DISTRIBUTION.md` 或 `release.yml` 已先跑過 `make-dmg.sh`）則**零重編直接送審**（若僅外層 DMG 漏簽則原地補簽外層）；若未傳入 DMG、傳入的是 ad-hoc DMG 或指定 `FORCE_REBUILD=1`，則僅呼叫一次 `./make-dmg.sh`：

```bash
#!/bin/bash
# 本機 / CI 標準公證與釘合(Staple)腳本 — 零重複編譯。
# 需要:
#   APPLE_CODESIGN_IDENTITY  e.g. "Developer ID Application: Your Name (TEAMID)"
#   以及下列三擇一 notarytool 認證:
#     A) APPLE_API_KEY_PATH + APPLE_API_KEY_ID + APPLE_API_ISSUER
#     B) NOTARYTOOL_PROFILE
#     C) APPLE_ID + APPLE_APP_SPECIFIC_PASSWORD + APPLE_TEAM_ID
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  echo "✗ 請設定 APPLE_CODESIGN_IDENTITY (Developer ID Application: …)" >&2
  echo "  目前僅能 ad-hoc / self-signed,無法公證。" >&2
  exit 2
fi

NOTARY_ARGS=()
if [ -n "${APPLE_API_KEY_PATH:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
  if [ ! -f "$APPLE_API_KEY_PATH" ]; then
    echo "✗ 找不到 APPLE_API_KEY_PATH: $APPLE_API_KEY_PATH" >&2
    exit 3
  fi
  NOTARY_ARGS=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
elif [ -n "${NOTARYTOOL_PROFILE:-}" ]; then
  NOTARY_ARGS=(--keychain-profile "$NOTARYTOOL_PROFILE")
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
  NOTARY_ARGS=(--apple-id "$APPLE_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD" --team-id "$APPLE_TEAM_ID")
else
  cat >&2 <<'EOF'
✗ 未設定 notarytool 認證。任選一種:

  A) App Store Connect API key (推薦 CI):
     APPLE_API_KEY_PATH / APPLE_API_KEY_ID / APPLE_API_ISSUER

  B) 本機 keychain profile:
     xcrun notarytool store-credentials "usage-meter-notary" ...
     NOTARYTOOL_PROFILE=usage-meter-notary

  C) Apple ID + app-specific password:
     APPLE_ID / APPLE_APP_SPECIFIC_PASSWORD / APPLE_TEAM_ID

詳見 docs/DISTRIBUTION.md
EOF
  exit 3
fi

DMG="${1:-}"
MOUNT_DIR=""
cleanup_mount() {
  if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
    rmdir "$MOUNT_DIR" 2>/dev/null || true
  fi
}
trap cleanup_mount EXIT INT TERM

# 檢查傳入之 DMG 內的 UsageMeter.app 是否已具備有效 Developer ID + Hardened Runtime 簽章
is_dmg_inner_app_ready() {
  local dmg_path="$1"
  [ -f "$dmg_path" ] || return 1
  MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-verify.XXXXXX")"
  hdiutil attach "$dmg_path" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
  local app_in_dmg="$MOUNT_DIR/UsageMeter.app"
  local ok=0
  if [ -d "$app_in_dmg" ] && codesign --verify --deep --strict "$app_in_dmg" 2>/dev/null; then
    local info
    info="$(codesign -dvv "$app_in_dmg" 2>&1 || true)"
    if printf '%s\n' "$info" | grep -q "Authority=Developer ID Application" \
       && printf '%s\n' "$info" | grep -Eq "flags=0x[0-9a-fA-F]+\(.*runtime"; then
      ok=1
    fi
  fi
  cleanup_mount
  MOUNT_DIR=""
  [ "$ok" -eq 1 ]
}

export APPLE_CODESIGN_IDENTITY
NEED_BUILD=1
if [ "${FORCE_REBUILD:-0}" != "1" ] && [ -n "$DMG" ] && [ -f "$DMG" ]; then
  if is_dmg_inner_app_ready "$DMG"; then
    echo "✓ 偵測到已具備 Developer ID + Hardened Runtime 簽章之映像檔，免重複編譯: $DMG"
    NEED_BUILD=0
    if ! codesign -dvv "$DMG" 2>&1 | grep -q "Authority=Developer ID Application"; then
      echo "▶ 補簽外層 DMG: $DMG"
      codesign --force --timestamp --identifier "com.mike.usagemeter.dmg" --sign "$APPLE_CODESIGN_IDENTITY" "$DMG"
    fi
  else
    echo "▶ $DMG 內部並非 Developer ID Hardened Runtime 簽章，執行單次重編與打包…"
  fi
fi

if [ "$NEED_BUILD" -eq 1 ]; then
  if [ -n "$DMG" ] && [ -z "${VERSION:-}" ]; then
    VERSION="$(basename "$DMG" | sed -E 's/^UsageMeter-//;s/\.dmg$//')"
    export VERSION
  fi
  DMG_OUT="${DMG:-}"
  if [ -n "$DMG_OUT" ]; then
    DMG_NAME="$DMG_OUT" ./make-dmg.sh
    DMG="$DMG_OUT"
  else
    ./make-dmg.sh
    VERSION_BUILT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' UsageMeter.app/Contents/Info.plist)"
    DMG="UsageMeter-${VERSION_BUILT}.dmg"
  fi
fi

echo "▶ 提交 Apple 公證: $DMG …"
xcrun notarytool submit "$DMG" "${NOTARY_ARGS[@]}" --wait

echo "▶ 釘合公證票據 (staple) …"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl -a -t open --context context:primary-signature -v "$DMG" || true

if [ -f "UsageMeter.dmg" ] && [ "$DMG" != "UsageMeter.dmg" ]; then
  cp -f "$DMG" "UsageMeter.dmg"
fi

echo "✓ 公證與釘合完成: $DMG"
```

#### D. 修改 `scripts/generate-appcast.sh`（完整檔案規格）

```bash
#!/bin/bash
# 從 Release DMG 產生 Sparkle appcast.xml（零工作區污染、主/備路徑統一驗簽）
#
# 用法:
#   VERSION=0.2.8 ./scripts/generate-appcast.sh UsageMeter-0.2.8.dmg
#
# 環境變數:
#   SPARKLE_PRIVATE_KEY_FILE  私鑰檔(預設 secrets/sparkle_ed_private.key)
#   APPCAST_OUT               輸出路徑(預設 appcast/appcast.xml)
#   REQUIRE_ED_SIGNATURE=1    無法產生有效 EdDSA 簽章時直接以非 0 退出且不覆寫目標檔(CI 用)
#   DOWNLOAD_BASE_URL         enclosure 下載前綴
#   RELEASE_NOTES_URL         完整更新說明連結
set -euo pipefail
cd "$(dirname "$0")/.."

DMG="${1:-}"
if [ -z "$DMG" ] || [ ! -f "$DMG" ]; then
  echo "用法: $0 <UsageMeter-x.y.z.dmg>" >&2
  exit 1
fi

DMG_BASENAME="$(basename "$DMG")"
VERSION="${VERSION:-}"
if [ -z "$VERSION" ]; then
  VERSION="$(printf '%s' "$DMG_BASENAME" | sed -E 's/^UsageMeter-//;s/\.dmg$//')"
fi
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
KEY_FILE="${SPARKLE_PRIVATE_KEY_FILE:-secrets/sparkle_ed_private.key}"
OUT="${APPCAST_OUT:-appcast/appcast.xml}"
DOWNLOAD_BASE="${DOWNLOAD_BASE_URL:-https://github.com/cpn565-stack/ai-usage-meter/releases/download/v${VERSION}}"
DOWNLOAD_PREFIX="${DOWNLOAD_BASE%/}/"
RELEASE_NOTES_URL="${RELEASE_NOTES_URL:-https://github.com/cpn565-stack/ai-usage-meter/releases/tag/v${VERSION}}"
TITLE="${APPCAST_TITLE:-UsageMeter $VERSION}"
NOTES_HTML="${APPCAST_NOTES_HTML:-<p>See <a href=\"${RELEASE_NOTES_URL}\">release notes</a>.</p>}"

SCRATCH_DIR="${SCRATCH:-$HOME/Library/Caches/usagemeter-build}"
GEN_APPCAST=""
for cand in \
  .build/artifacts/sparkle/Sparkle/bin/generate_appcast \
  "$SCRATCH_DIR/artifacts/sparkle/Sparkle/bin/generate_appcast" \
  "$HOME/Library/Caches/usagemeter-build/artifacts/sparkle/Sparkle/bin/generate_appcast"
do
  if [ -x "$cand" ]; then GEN_APPCAST="$cand"; break; fi
done

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-appcast.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT INT TERM
CANDIDATE_XML="$STAGE/candidate-appcast.xml"

GENERATED_PRIMARY=0
if [ -n "$GEN_APPCAST" ] && [ -f "$KEY_FILE" ]; then
  echo "▶ generate_appcast --ed-key-file（使用隔離暫存目錄）…"
  ARCHIVE_DIR="$STAGE/archives"
  mkdir -p "$ARCHIVE_DIR"
  cp "$DMG" "$ARCHIVE_DIR/$DMG_BASENAME"
  if "$GEN_APPCAST" \
      --ed-key-file "$KEY_FILE" \
      --download-url-prefix "$DOWNLOAD_PREFIX" \
      --full-release-notes-url "$RELEASE_NOTES_URL" \
      -o "$CANDIDATE_XML" \
      "$ARCHIVE_DIR"; then
    if [ -s "$CANDIDATE_XML" ]; then
      GENERATED_PRIMARY=1
    fi
  else
    echo "⚠ generate_appcast 執行失敗，改嘗試手寫 fallback…" >&2
  fi
fi

if [ "$GENERATED_PRIMARY" -eq 0 ]; then
  # 手寫 fallback:用 sign_update 對 dmg 簽 enclosure(只讀檔案私鑰,絕不讀 Keychain 避免彈窗)
  LENGTH="$(wc -c < "$DMG" | tr -d ' ')"
  PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
  ED_SIG=""
  SIGN_UPDATE=""
  for cand in \
    .build/artifacts/sparkle/Sparkle/bin/sign_update \
    "$SCRATCH_DIR/artifacts/sparkle/Sparkle/bin/sign_update" \
    "$HOME/Library/Caches/usagemeter-build/artifacts/sparkle/Sparkle/bin/sign_update"
  do
    if [ -x "$cand" ]; then SIGN_UPDATE="$cand"; break; fi
  done

  if [ -n "$SIGN_UPDATE" ]; then
    if [ ! -f "$KEY_FILE" ]; then
      echo "✗ 缺少私鑰檔 $KEY_FILE — 請用 generate_keys -x 匯出，或設定 SPARKLE_PRIVATE_KEY_FILE" >&2
    else
      echo "▶ sign_update --ed-key-file $KEY_FILE（跳過 Keychain）"
      LINE="$("$SIGN_UPDATE" --ed-key-file "$KEY_FILE" "$DMG" 2>/dev/null | tail -1 || true)"
      if [[ "$LINE" == *sparkle:edSignature=* ]]; then
        ED_SIG="$(printf '%s' "$LINE" | sed -E 's/.*sparkle:edSignature="([^"]+)".*/\1/')"
      fi
    fi
  fi

  SIG_ATTR=""
  if [ -n "$ED_SIG" ]; then
    SIG_ATTR="sparkle:edSignature=\"${ED_SIG}\""
  fi

  cat > "$CANDIDATE_XML" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>UsageMeter</title>
    <link>https://github.com/cpn565-stack/ai-usage-meter</link>
    <description>UsageMeter updates</description>
    <language>en</language>
    <item>
      <title>${TITLE}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:fullReleaseNotesLink>${RELEASE_NOTES_URL}</sparkle:fullReleaseNotesLink>
      <description><![CDATA[${NOTES_HTML}]]></description>
      <sparkle:version>${BUILD_NUMBER}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure
        url="${DOWNLOAD_PREFIX}${DMG_BASENAME}"
        sparkle:version="${BUILD_NUMBER}"
        sparkle:shortVersionString="${VERSION}"
        length="${LENGTH}"
        type="application/octet-stream"
        ${SIG_ATTR}
      />
    </item>
  </channel>
</rss>
XML
fi

# ── 統一最終驗簽與結構完整性 Gate（主路徑與 fallback 皆必經此處，通過後才覆寫 $OUT）──
if command -v xmllint >/dev/null 2>&1; then
  if ! xmllint --noout "$CANDIDATE_XML"; then
    echo "✗ 產出之 appcast XML 語法無效" >&2
    exit 1
  fi
fi

if ! grep -Fq "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" "$CANDIDATE_XML"; then
  echo "✗ appcast 缺少 <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" >&2
  exit 1
fi

if ! grep -Fq "url=\"${DOWNLOAD_PREFIX}${DMG_BASENAME}\"" "$CANDIDATE_XML"; then
  echo "✗ appcast enclosure URL 不符預期: ${DOWNLOAD_PREFIX}${DMG_BASENAME}" >&2
  exit 1
fi

EXTRACTED_SIG="$(grep -Eo 'sparkle:edSignature="[A-Za-z0-9+/=]{40,}"' "$CANDIDATE_XML" | head -1 | sed -E 's/^sparkle:edSignature="([^"]+)"$/\1/' || true)"
if [ -z "$EXTRACTED_SIG" ]; then
  echo "⚠ 缺少有效 EdDSA 簽章 (sparkle:edSignature)" >&2
  if [ "${REQUIRE_ED_SIGNATURE:-0}" = "1" ]; then
    echo "✗ REQUIRE_ED_SIGNATURE=1 — 拒絕寫出未簽章 appcast（目標檔 $OUT 保持未修改）" >&2
    exit 1
  fi
else
  echo "  edSignature: ${EXTRACTED_SIG:0:16}…"
fi

mkdir -p "$(dirname "$OUT")"
cp "$CANDIDATE_XML" "$OUT"
echo "✓ 寫入 $OUT"
cat "$OUT"
```

#### E. 修改 `.gitignore` 與清理工作區殘留

在 `.gitignore` 第 `7` 行 `*.dmg` 下方補入暫存與建置目錄忽略規則，並於施工時移除目前殘留之未追蹤目錄 `rm -rf appcast/_staging`：

```gitignore
# Packaged artifacts (distributed via GitHub Releases, not committed)
UsageMeter.app/
*.dmg
dist/
appcast/_staging/
```

### 4.4 單項重現與驗收案例表（`FIX-03`）

| 案例編號 | 測試場景 | 前置與輸入條件 | 預期結果與驗收判準 |
| :--- | :--- | :--- | :--- |
| **`CASE-15`** | 消除 `--deep` 與靜默降級分支 | 檢視 `package.sh` 簽章邏輯並執行 `./package.sh` | `package.sh` 不含任何 `codesign ... --deep --sign` 或 `\|\|` 降級分支；`codesign --verify --deep --strict --verbose=2 UsageMeter.app` 零錯誤通過。 |
| **`CASE-16`** | 宿主 Entitlements 隔離邊界 | 建立測試用 `test.entitlements`（含自訂鍵）並執行 `ENTITLEMENTS_FILE=test.entitlements ./package.sh` | `codesign -d --entitlements - --xml` 檢查確認：`UsageMeter.app` 含該自訂鍵，而 `Installer.xpc`、`Downloader.xpc`、`Autoupdate`、`Updater.app`、`Sparkle.framework` **完全不含**宿主自訂鍵，且 `Autoupdate` 已清除無團隊前綴之 `com.apple.application-identifier`。 |
| **`CASE-17`** | `make-dmg.sh` `SKIP_PACKAGE=1` 與符號連結保護 | 先執行 `./package.sh`，再執行 `SKIP_PACKAGE=1 ./make-dmg.sh`，掛載產出之 DMG 檢驗 | `package.sh` 不被二次呼叫；掛載後 `Sparkle.framework/Sparkle` 仍為符號連結（`test -L`），且 `codesign --verify --deep --strict` 對掛載內 `UsageMeter.app` 通過。 |
| **`CASE-18`** | `notarize.sh` 前置憑證快篩與零重複編譯 | 未設 `APPLE_CODESIGN_IDENTITY` 時執行 `./scripts/notarize.sh`；設假 `APPLE_CODESIGN_IDENTITY` 但不設 `NOTARY_ARGS` 執行 `./scripts/notarize.sh` | 分別立即以退出碼 `2` 與 `3` 結束，完全不觸發 `swift build` 或 `package.sh`。 |
| **`CASE-19`** | `generate-appcast.sh` 零暫存污染 | 執行 `./scripts/generate-appcast.sh UsageMeter.dmg`（或任一測試 DMG） | 執行結束（無論成功或失敗）後，`git status --short` 無 `appcast/_staging/` 未追蹤項目。 |
| **`CASE-20`** | `REQUIRE_ED_SIGNATURE=1` 強制攔截且不破壞既有 `$OUT` | 先準備一份已知內容之暫存 `out.xml`，執行 `APPCAST_OUT=out.xml SPARKLE_PRIVATE_KEY_FILE=/nonexistent REQUIRE_ED_SIGNATURE=1 ./scripts/generate-appcast.sh UsageMeter.dmg` | 腳本以退出碼 `1` 失敗，且 `out.xml` 原有內容 100% 未被覆寫。 |
| **`CASE-21`** | 主路徑產出完整簽章、Release Notes 與 `arm64` | 於隔離暫存目錄用 Sparkle `generate_keys -x` 產生**測試專用臨時金鑰**簽署測試 DMG | 產出之 XML 通過 `xmllint --noout`，同時包含非空 `sparkle:edSignature`、`<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`、`<sparkle:fullReleaseNotesLink>` 與正確 GitHub Releases 下載網址。 |
| **`CASE-22`** | 手寫 Fallback 路徑格式一致性 | 暫時隱藏 `GEN_APPCAST`（或傳入純 `sign_update` 環境）搭配測試專用臨時金鑰執行 `generate-appcast.sh` | Fallback 產出之 XML 同樣包含非空 `sparkle:edSignature`、`<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>` 與 `<sparkle:fullReleaseNotesLink>`。 |

---

## 第 5 節：逐檔修改總表（File-by-File Execution Checklist）

施工時請嚴格依下表編號 **1 → 16** 順序推進，確保每一步皆可獨立編譯與驗證，且**嚴禁觸碰 `Sources/UsageMeter/Prefs.swift` 與 `secrets/`**：

| 順序 | 動作 | 檔案路徑 | 目標型別／函式／區段 | 施工重點與注意事項 | 對應項目 |
| :---: | :---: | :--- | :--- | :--- | :---: |
| **1** | **新增** | `Sources/UsageMeter/AtomicSecureFile.swift` | `KeyedAsyncMutex`、`AtomicSecureFile` | 實作 `lock/unlock`、`resolveTargetPath`、`ensurePrivateDirectory`（`0o700`）、`writePrivateData`（`O_CREAT\|O_EXCL\|O_NOFOLLOW` `0o600` + `fchmod` + `fsync` + `rename`）、`tightenFilePermissionsIfNeeded`、`convergeUserCredentialPermissions`。 | `FIX-01` |
| **2** | **修改** | `Sources/UsageMeter/AppSupportCache.swift` | `directory`, `fileURL`, `readData`, `writeData`, `remove` | 支援可選 `baseDirectory: URL? = nil` 供測試隔離；目錄走 `ensurePrivateDirectory`，寫檔走 `writePrivateData`，讀檔收斂既有 `0o644` 權限。 | `FIX-01` |
| **3** | **修改** | `Sources/UsageMeter/FileBackups.swift` | `backupBeforeWrite(path:tag:keep:)` | 解析目標實質路徑，確保 `.UsageMeterBackups` 為 `0o700`，並以 `writePrivateData` 寫入 `0o600` 備份檔。 | `FIX-01` |
| **4** | **修改** | `Sources/UsageMeter/ClaudeProvider.swift` | `keyLock`, `safeStorageKey`, `loadStore`, `refreshAndPersist` | 補 `keyLock` 保護 `cachedKey`；支援預設參數 `configFilePath` / `keyOverride` / `postToken`；加入互斥鎖、續期前重讀、400/401 重讀救援、寫回前重讀 `cfg` 與 `tokenCache` 合併及 `writePrivateData`。 | `FIX-01` |
| **5** | **修改** | `Sources/UsageMeter/CodexProvider.swift` | `jwtExpiry`, `refreshAndPersist` | `jwtExpiry` 改用 `number(...)`；`refreshAndPersist` 支援預設 `postToken`，加入互斥鎖、續期前重讀、400/401 重讀救援、寫回前重讀 `root` 合併及 `writePrivateData`。 | `FIX-01` |
| **6** | **修改** | `Sources/UsageMeter/GrokProvider.swift` | `loadStore`, `refreshAndPersist` | 支援預設 `filePath` / `postForm`，加入互斥鎖、續期前重讀、400/401 重讀救援、寫回前重讀 `root` 合併及 `writePrivateData`。 | `FIX-01` |
| **7** | **修改** | `Sources/UsageMeter/GeminiProvider.swift` | `liveMemoryCreds`, `setLiveMemoryCreds`, `invalidateCredsCache`, `ensureAccountCreds`, `ensureCreds` | 將 `cachedCreds` 全數納入 `memLock` 並移除 `cachedCreds!` 強制解包；`ensureAccountCreds` 與 `ensureCreds` 加入 `KeyedAsyncMutex`。 | `FIX-01` |
| **8** | **修改** | `Sources/UsageMeter/App.swift` | `applicationDidFinishLaunching` | 在建立 `UsageStore()` 前呼叫 `AtomicSecureFile.convergeUserCredentialPermissions()`。 | `FIX-01` |
| **9** | **修改** | `Sources/UsageMeter/main.swift` | `--refresh-claude`、`--once` 分支 | 在上述兩個實戰 CLI 分支入口呼叫 `AtomicSecureFile.convergeUserCredentialPermissions()`；`--diagnose` 與 `--self-test` 保持不呼叫。 | `FIX-01` |
| **10** | **修改** | `Sources/UsageMeter/ParserSelfTests.swift` | `run()` 及新增 4 個測試函式 | 新增 `testAtomicSecureFileAndSymlinkSafety`、`testStartupPermissionConvergenceAndBackups`、`testClaudeRefreshTOCTOUAndMerge`、`testCodexConcurrentRefreshDedupAndRescue`。 | `FIX-01` |
| **11** | **修改** | `.gitignore` | Packaged artifacts 區段 | 新增 `dist/` 與 `appcast/_staging/`；並刪除工作區未追蹤殘留目錄 `appcast/_staging/`。 | `FIX-03` |
| **12** | **修改** | `package.sh` | Sparkle 複製、xattr 清理與簽章區段 | `cp -R` 改 `cp -a`；新增 `xattr -cr "$APP"`；移除 `--deep` 與 `\|\|` fallback，改用 `sign_inside_out` 六步簽章與 `codesign --verify --deep --strict --verbose=2 "$APP"`。 | `FIX-03` |
| **13** | **修改** | `make-dmg.sh` | 全檔 | 升級 `set -euo pipefail`、支援 `SKIP_PACKAGE=1`、`mktemp -d` + `trap`、`cp -a` 保留 symlink，以及 `APPLE_CODESIGN_IDENTITY` 外層 DMG 簽章。 | `FIX-03` |
| **14** | **修改** | `scripts/notarize.sh` | 全檔 | 前置驗證 `APPLE_CODESIGN_IDENTITY` 與 `notarytool` 認證；新增 `is_dmg_inner_app_ready` 掛載檢查免除重複編譯；補齊 `spctl` 檢查與 `UsageMeter.dmg` 同步。 | `FIX-03` |
| **15** | **修改** | `scripts/generate-appcast.sh` | 全檔 | 改用 `mktemp -d` + `trap`；主路徑補 `--download-url-prefix` 與 `--full-release-notes-url`；fallback 補 `arm64` 與 `fullReleaseNotesLink`；移除提前 `exit 0`，通過統一驗簽與 `xmllint` Gate 後才寫入 `$OUT`。 | `FIX-03` |
| **16** | **修改** | `.github/workflows/build.yml`<br>`.github/workflows/release.yml` | 全檔 | `build.yml` 降權為 `contents: read` 並移除 `v*` tag；`release.yml` 共用 `SCRATCH=.build`、強制執行 release `--self-test`、Python 安全注入 `Secrets.swift`、補 `set-key-partition-list`、私鑰存 `$RUNNER_TEMP`（`0600`）、推送 `main` 加入 4 次 `git pull --rebase` 重試與版號防倒退守衛。 | `FIX-02` |

---

## 第 6 節：隔離環境驗證指令與自動化測試規格

施工完成後，工程師或 AI Agent 必須依序執行以下**完全不碰觸真實使用者憑證檔、不讀取 `secrets/` 私鑰、不寫入正式 `appcast/appcast.xml`** 的本機隔離驗證指令，且全數退出碼必須為 `0`：

```bash
cd /Users/mike/Projects/AI-work/ai-usage-meter

# 1. Shell 腳本靜態語法檢查
bash -n package.sh make-dmg.sh scripts/notarize.sh scripts/generate-appcast.sh scripts/verify.sh

# 2. 完整 Debug + Release 編譯與離線回歸測試（涵蓋 Parser、Layout、AtomicSecureFile、TOCTOU 合併與 10 路併發鎖）
./scripts/verify.sh

# 3. 驗證 Sparkle 2 六步由內而外簽章與宿主 Entitlements 隔離邊界（使用暫存測試 entitlements，測完自動還原）
TEST_TMP="$(mktemp -d)"
cat > "$TEST_TMP/host.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.mike.usagemeter.test-marker</key><true/></dict></plist>
PLIST

ENTITLEMENTS_FILE="$TEST_TMP/host.entitlements" ./package.sh
codesign --verify --deep --strict --verbose=2 UsageMeter.app
# 確認主程式帶有宿主 entitlement，而內層 Autoupdate 與 Installer.xpc 未被污染且無無團隊前綴 application-identifier
codesign -d --entitlements - --xml UsageMeter.app 2>/dev/null | grep -q "com.mike.usagemeter.test-marker"
! codesign -d --entitlements - --xml UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate 2>/dev/null | grep -q "com.mike.usagemeter.test-marker"
! codesign -d --entitlements - --xml UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate 2>/dev/null | grep -q "org.sparkle-project.Sparkle.Autoupdate"
! codesign -d --entitlements - --xml UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc 2>/dev/null | grep -q "com.mike.usagemeter.test-marker"

# 恢復標準乾淨打包並驗證 SKIP_PACKAGE=1 製包 DMG
./package.sh
DMG_NAME="$TEST_TMP/UsageMeter-test.dmg" SKIP_PACKAGE=1 VERSION=0.2.8-test ./make-dmg.sh

# 4. 驗證 notarize.sh 前置攔截退出碼（不連線 Apple、不觸發重編）
(unset APPLE_CODESIGN_IDENTITY; ./scripts/notarize.sh "$TEST_TMP/UsageMeter-test.dmg" >/dev/null 2>&1 && exit 1 || [ $? -eq 2 ])
(APPLE_CODESIGN_IDENTITY="Developer ID Application: Dummy (0000000000)" ./scripts/notarize.sh "$TEST_TMP/UsageMeter-test.dmg" >/dev/null 2>&1 && exit 1 || [ $? -eq 3 ])

# 5. 在隔離暫存區驗證 generate-appcast.sh 正向簽章與負向攔截（絕不讀取 secrets/、絕不改寫 appcast/appcast.xml）
printf 'sentinel\n' > "$TEST_TMP/protected-appcast.xml"
(APPCAST_OUT="$TEST_TMP/protected-appcast.xml" SPARKLE_PRIVATE_KEY_FILE="$TEST_TMP/missing.key" REQUIRE_ED_SIGNATURE=1 \
  ./scripts/generate-appcast.sh "$TEST_TMP/UsageMeter-test.dmg" >/dev/null 2>&1 && exit 1 || echo "✓ 無私鑰時正確攔截")
grep -qx 'sentinel' "$TEST_TMP/protected-appcast.xml"   # 確認攔截失敗時絕未覆寫既有輸出檔

# 用 openssl / Python 或臨時金鑰驗證簽章輸出與零 _staging 污染（若環境裝有 Sparkle sign_update，以合成 32-byte seed base64 測試）
TEST_SEED_KEY="$TEST_TMP/ephemeral_ed.key"
python3 -c 'import base64, os, pathlib; pathlib.Path("'"$TEST_SEED_KEY"'").write_text(base64.b64encode(os.urandom(32)).decode()+"\n")'
chmod 600 "$TEST_SEED_KEY"
VERSION=0.2.8-test BUILD_NUMBER=999 APPCAST_OUT="$TEST_TMP/signed-appcast.xml" SPARKLE_PRIVATE_KEY_FILE="$TEST_SEED_KEY" REQUIRE_ED_SIGNATURE=1 \
  ./scripts/generate-appcast.sh "$TEST_TMP/UsageMeter-test.dmg" >/dev/null
xmllint --noout "$TEST_TMP/signed-appcast.xml"
grep -Eq 'sparkle:edSignature="[A-Za-z0-9+/=]{40,}"' "$TEST_TMP/signed-appcast.xml"
grep -Fq '<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>' "$TEST_TMP/signed-appcast.xml"
grep -Fq 'https://github.com/cpn565-stack/ai-usage-meter/releases/tag/v0.2.8-test' "$TEST_TMP/signed-appcast.xml"

rm -rf "$TEST_TMP"
git status --short   # 驗證無 appcast/_staging/ 殘留，且既有 M Sources/UsageMeter/Prefs.swift 完好保留
```

---

## 第 7 節：部署順序、正式機／發版 Gate 與安全回滾規範

### 7.1 同批原子提交與部署順序

1. **原子提交邊界**：
   - `FIX-01`（`AtomicSecureFile.swift` 及各 Provider／SelfTests）、`FIX-03`（`package.sh`、`make-dmg.sh`、`scripts/notarize.sh`、`scripts/generate-appcast.sh`、`.gitignore`）與 `FIX-02`（`.github/workflows/{build,release}.yml`）必須於打下一個 `v*` 發版 Tag 前全部合併入 `main`。
   - 注意工作區的 `Sources/UsageMeter/Prefs.swift` 既有修改若尚未納入本次 P0 commit，應使用明確檔案清單 `git add <P0 清單檔案>` 提交，切勿使用盲目 `git add -A` 混入非預期變更或本地產物。
2. **雲端乾跑驗證 Gate（Tag 發版前必做）**：
   - 合併至 `main` 後，先於 GitHub Actions 介面手動觸發一次 **`Release` → `Run workflow`（`workflow_dispatch` 乾跑模式）**。
   - 確認 `Build & run self-tests (release gate)`、`Package DMG`、`Generate appcast` 全綠，並下載乾跑 Artifact 抽檢 `appcast.xml` 內含 `sparkle:edSignature` 與 `arm64` 後，方可推送正式 `v0.2.9`（或下一版號）Tag。

### 7.2 正式發版環境前提與快取注意事項

1. **GitHub Actions Secrets 狀態盤點**：
   - **目前必備 Secret**：`SPARKLE_PRIVATE_KEY`（缺席時 `release.yml` 硬性失敗，防止發出未簽章更新）、`GEMINI_CLIENT_ID`、`GEMINI_CLIENT_SECRET`。
   - **【待正式機確認：Apple Developer ID 與公證啟用前提】**：當維護者完成 Apple Developer Program 註冊並配置 `APPLE_CODESIGN_IDENTITY`、`BUILD_CERTIFICATE_BASE64`、`P12_PASSWORD`、`KEYCHAIN_PASSWORD`、`APPLE_API_KEY_BASE64`、`APPLE_API_KEY_ID`、`APPLE_API_ISSUER` 共 7 項 Secrets 後，無須再修改任何腳本或 YAML，`release.yml` 即自動切換為 Developer ID 六階段 Hardened Runtime 簽章＋外層 DMG 簽章＋`notarytool` 公證釘合模式。未配置前則自動維持乾淨的六階段 Ad-hoc 簽章發布。
2. **Sparkle 工具與 CDN 快取注意事項**：
   - **本機 `Sparkle_generate_appcast` 快取**：Sparkle 的 `generate_appcast` 會在 `~/Library/Caches/Sparkle_generate_appcast/` 快取依檔名雜湊解壓過的 DMG 內容；本機若以**相同版號與相同檔名**重打 DMG，務必遞增 `BUILD_NUMBER` 或先清除 `rm -rf ~/Library/Caches/Sparkle_generate_appcast`，避免沿用舊解壓快取。
   - **GitHub Raw Feed 快取**：`SUFeedURL` 指向 `raw.githubusercontent.com/.../main/appcast/appcast.xml`，GitHub Fastly CDN 對 raw 檔案有約 **300 秒（5 分鐘）** TTL；`Commit appcast to main` 完成後 5 分鐘內本機手動點選「檢查更新…」若仍讀到舊 XML 屬正常 CDN 快取行為，切勿在 5 分鐘內誤判重推 Tag。

### 7.3 安全回滾規範（Zero-Data-Loss Rollback Plan）

1. **本機憑證異常回滾**：
   - 每次 UsageMeter 寫回 `Claude/config.json`、`~/.codex*/auth.json`、`~/.grok/auth.json` 前，`FileBackups` 皆在同目錄 `.UsageMeterBackups/`（`0o700`）保留最近 3 份 `0o600` 備份檔（`<檔名>.<tag>.<yyyyMMdd-HHmmss-SSS>.bak`）。
   - 若因上游供應商變更 JSON 格式導致官方客戶端讀取異常，可直接關閉 UsageMeter 並以最新一份 `.bak` 原子還原：
     ```bash
     # 範例：還原預設 Codex 憑證
     LATEST_BAK="$(ls -t "$HOME/.codex/.UsageMeterBackups/auth.json.codex."*.bak | head -1)"
     install -m 600 "$LATEST_BAK" "$HOME/.codex/auth.json"
     ```
2. **線上發版／Sparkle 自動更新緊急回滾**：
   - 若新發布之 `vX.Y.Z` 發現嚴重執行期缺陷：
     1. **立即止血推播（< 1 分鐘）**：在 `main` 分支對更新 `appcast/appcast.xml` 的該筆 commit 執行 `git revert <appcast-commit-sha> && git push origin main`，使尚未升級的裝機端在 CDN TTL（5 分鐘）過後不再收到 `vX.Y.Z` 更新通知；同時於 GitHub Releases 將 `vX.Y.Z` 標記為 Pre-release 或下架問題 DMG。
     2. **禁止覆寫舊 Tag 或回退 `CFBundleVersion`**：Sparkle 以整數 `CFBundleVersion`（`git rev-list --count HEAD`）嚴格比較新舊；修復缺陷後必須在 `main` 提交修復並打上**新版本 Tag**（例如 `vX.Y.(Z+1)`），此時 commit 總數自然大於問題版，已升上 `vX.Y.Z` 與停留在舊版的所有用戶皆可平滑升級至修復版。
