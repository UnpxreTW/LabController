# LabController

給 Apple 平台的 GitLab 控制器，目前提供一個相容 runner 協定的 CI 執行器。

向一座 GitLab 站台領 CI job，在用完即丟的 Apple silicon 環境裡跑完，再把結果送回站台。

規劃中、還不能用：把倉庫上的動靜轉成結構化事件，並以 MCP 控制面把狀態與事件提供給 LLM agent。事件這一側目前只有函式庫裡的輪詢與去重元件，還沒有接進任何指令；MCP 控制面還沒有開始實作。

> 尚在初期——API 與範圍都還在調整。

## 需求

- Apple silicon，macOS 15 以上
- Swift 6 工具鏈；CI 以 Xcode 26.3 建置與測試
- 一座連得到的 GitLab 站台
- 聽在 Unix socket 上的 nymph，以及一份它每件 job 都複製得出來的基底

## 建置

```sh
swift build -c release
```

## 註冊 runner

先在 GitLab 上建好 runner，把當時拿到的認證 token 存成檔案，再用 `register` 向站台確認它可用：

```sh
lab-controller register \
  --host https://gitlab.example.com \
  --token "$(cat /path/to/runner-token)"
```

確認過就印出那台 runner 的識別碼，不寫任何檔案；同一個檔案接著給 `run` 用。描述、標籤這些設定在 GitLab 上建 runner 時就定了，所以這裡不收 `--description`。指令執行期間，`--token` 的值在行程清單裡看得到；直接打在指令列上還會留進 shell 歷史，像上面那樣從檔案帶入就不會。

站台還開放舊式註冊時，也可以拿註冊 token 換一份認證 token，`register` 會把它印出來：

```sh
lab-controller register \
  --host https://gitlab.example.com \
  --registration-token <註冊 token> \
  --description "lab controller"
```

那份認證 token 只在這道指令的輸出裡出現，不寫進任何檔案，也不會再顯示第二次；請自己存到 `run` 讀得到的地方。

## 執行

```sh
lab-controller run \
  --host https://gitlab.example.com \
  --token-file /path/to/runner-token \
  --golden <基底別名> \
  --os mac
```

`run` 向站台領一件 job，在一台自基底複製出來的環境裡跑完，焚毀那台環境，然後再領下一件——直到收到停止訊號為止；給了 `--once` 就只處理一件。

跑 job 的期間每分鐘向站台回報一次「還在跑」。站台在這段期間取消了那件 job 時，下一次回報就會被擋下，`run` 隨即焚毀那台環境、不讓它跑到自己的時間上限；回報送不出去（站台或網路暫時不在）不算取消，下一分鐘照常再送。

跑 job 的期間每 3 秒把新增的 log 附到 job 頁面上，沒有新內容就不送。一個步驟的輸出在那個步驟跑完之後才拿得到，所以頁面上的 log 是一個步驟接一個步驟出現，不是逐行出現。站台說這件 job 已不在執行中時，環境同樣隨即焚毀；站台只是拒收 log、沒說 job 的狀態時，先停止附 log、不立刻停 job，要不要停由下一次「還在跑」的回報決定。

`run` 的認證 token 只從檔案讀、不開放旗標給：`run` 是常駐的，旗標會一直留在行程清單裡，而那把 token 等於站台交給這台 runner 的每一件 job。

| 選項 | 預設 | 作用 |
| --- | --- | --- |
| `--host` | 必填 | GitLab 站台的基底網址。 |
| `--token-file` | 必填 | 存著 runner 認證 token 的檔案。 |
| `--golden` | 必填 | 每件 job 各複製一份的基底別名。 |
| `--os` | 必填 | 要開哪一種環境：`mac` 或 `linux`。 |
| `--socket` | nymph 自己算出來的路徑 | nymph socket 的路徑；只在 `--backend nymph` 時收。 |
| `--backend` | `nymph` | 開環境經哪一個後端：`nymph` 直連 nymph，`broker` 經席位代理排隊等席位（見下節）。 |
| `--broker-socket` | 無 | 席位代理 socket 的路徑；`--backend broker` 時必填，其餘時候不收。 |
| `--registry` | 家目錄下的 `.lab-controller/sessions.json` | 記錄本行程開出去哪些環境的檔案；重啟之後靠它回收上一輪留下的殘骸。同一台機器跑兩份時各給一份，並放在只有擁有者寫得進去的目錄下。 |
| `--cpus` | `4` | 每台環境要幾顆 vCPU。 |
| `--memory-gib` | `4` | 每台環境要多少記憶體，單位 GiB。 |
| `--readiness-timeout` | `180` | 等一台剛開好的環境開始收命令的秒數。 |
| `--stop-grace` | `30` | 收到停止訊號之後，跑著的 job 還能再跑幾秒。 |
| `--once` | 關 | 處理完一件 job 就結束。 |
| `--log-level` | `info` | 紀錄門檻；未給時看 `LOG_LEVEL`。 |

## 經席位代理開環境

`--backend broker` 時，開環境的請求改送到 `--broker-socket` 指定的席位代理，排隊等到一個席位才開機；其餘請求與 nymph 直連時相同。這件 job 最多排隊等它剩下的時間預算，扣掉 `--readiness-timeout` 與留給取碼和收尾的 60 秒；不足 1 秒時仍等 1 秒。

時限內沒輪到席位（`seat_wait_timeout`）、記憶體不夠（`insufficient_memory`）、網路未備妥（`network_not_ready`），都與 nymph 的 `admission_denied` 同樣當成「當下沒有餘裕」：隔 15 秒再問一次，等待吃的是這件 job 自己的時間預算，用完才收成環境層失敗。

等環境的期間，停止寬限用完、站台取消了這件 job、或這件 job 的時間預算用完時，那條連線會立刻關掉：還在排隊的請求離隊，已經在開機的環境由席位代理在開好之後焚毀。這需要席位代理會在連線關掉時收拾，否則那台環境會留著、沒有人收。直連 nymph 時不關連線，行程還在就等環境開好再當場焚毀。

## 紀錄

紀錄逐行寫到 stderr，一次一行——行程在緩衝區還沒送出去之前就被殺掉時，紀錄檔才留得下東西。門檻先看 `--log-level`，再看 `LOG_LEVEL`，兩者都沒有才是 `info`。`--log-level` 給了不是層級的值會跟其他旗標一樣被拒收；`LOG_LEVEL` 給了不是層級的值則提醒一次之後落回 `info`，環境變數打錯字不會讓命令起不來。

每跑完一件 job、結果也送回站台之後寫一行，尾端的 `stageElapsed` 是各段開始時離起點（檔案樹鋪好的那一刻）的秒數，與 job 頁面上 `[lab_controller] stage=` 那幾行的 `elapsed` 相同；一段花了多久，拿下一段的值減去它的值。`workspace` 那一段是等環境開起來的時間，`guest` 從環境開好起算；最後的 `finish` 是到步驟與產物收集結束為止的長度，正常跑完時不含焚毀環境、上傳產物與回寫：

```text
job 7 outcome=completed acceptance=written traceComplete=true stageElapsed=workspace:0.000,guest:41.207,checkout:41.207,step[0]:43.518,finish:98.004
```

## 常駐在服務管理器底下

收到停止訊號時，已經在跑的那件 job 有 `--stop-grace` 秒可以自己跑完。寬限用完就焚毀它的環境、把這件 job 回報成環境層失敗——站台讀到的是可重試，會把它交給另一台 runner，而不是讓它一路跑到站台自己判它死掉。

服務管理器給的收工寬限要設得比 `--stop-grace` 長：launchd 預設 20 秒，而 `--stop-grace` 預設 30 秒，行程會在自己的寬限還沒用完時就被強殺，回寫送不出去，那段寬限也就白等了。

## 開發

```sh
swift build
swift test
```

格式化走 SwiftStyleKit 的 command plugin：

```sh
swift package plugin --allow-writing-to-package-directory format-source-code
```

風格檢查掛在各 target 的 SwiftStyleLint build tool plugin 上，`swift build` 時一併跑、以 warning 呈現；要讓 warning 升成 error，建置前設 `SWIFTSTYLELINT_STRICT=1`。

CI（`.github/workflows/ci.yml`）在每支 pull request 與推上 `main` 時跑 `swift build` 與 `swift test`，Xcode 釘在 26.3；另一支 `reuse.yml` 驗授權標頭合不合 REUSE 規範。
