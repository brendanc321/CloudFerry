# Getting started with CloudFerry

[English](#english) · [中文](#中文)

<a id="english"></a>

CloudFerry backs up camera cards and folders straight to Google Drive, with many files uploading at once, and lets you browse and download your Drive like Finder.
Nothing is copied to your Mac first, so a full disk is not a problem.

## 1. Install

1. Download **`CloudFerry-x.y.z-arm64.dmg`** from the [latest release](https://github.com/brendanc321/CloudFerry/releases/latest).
2. Open it and drag **CloudFerry** into **Applications**. If you open CloudFerry straight from the disk image instead, it offers to move itself into Applications.
3. **First launch.** CloudFerry is free and open source, but it isn't notarized by Apple (that requires a paid developer account), so macOS blocks it the first time:
   - Open CloudFerry once. When macOS says it can't verify the app, click **Done**.
   - Go to **System Settings → Privacy & Security**, scroll down to *"CloudFerry was blocked…"*, click **Open Anyway** and confirm.
   - *Or* run once in Terminal:
     ```bash
     xattr -dr com.apple.quarantine /Applications/CloudFerry.app
     ```

You need macOS 13 or later on an Apple Silicon Mac. rclone is built in.

## 2. Connect Google Drive

The first time you open CloudFerry, a short setup appears:

1. **Language and tour.** Pick one of 9 languages (your Mac's language is marked *Recommended*), then flip through a six-card tour. Replay it any time from **Help → Show Tutorial…**; change the language in **Settings → Language**.
2. **Choose how to connect:**
   - **Quick start** (about 1 minute): sign in to Google in your browser. This uses rclone's built-in key, which is shared by every rclone user, so Google throttles it and could switch it off at any time. Good for trying CloudFerry or moving a few files.
   - **Your own Google key** (about 5 minutes, free, recommended for big backups): follow the in-app checklist. Only you use this key, so uploads stay fast and steady. Step by step: [Set up your own Google key](setup-google.md).
3. **Sign in.** Your browser opens Google's sign-in page. If it doesn't, click **Open** or **Copy link** in CloudFerry. A **Stuck?** list with tips opens by itself after a minute, and **Cancel sign-in** stops waiting.
4. **Connected.** CloudFerry tests the connection and only then says it's connected, showing the Google account it connected to.
5. **Backup folder.** Pick the folder in your Drive that backups go into (default `CloudFerry-Backup`). It's created on the first backup if it doesn't exist.

Closed the setup, or want to connect again later? Use **CloudFerry → Set Up Google Drive…**, or the **Remotes** page.
You can start with Quick start and switch to your own key later with **Remotes → Use my own key…**. Your files, backup folders, queue and history stay as they are.

## 3. Back up a camera card

Plug in a camera card. The **Back up cards** window appears (you can also click **Back up…** next to the card on the Transfers page, or drag the card onto the window).

- **Shoot date:** read from the clips' recording date. CloudFerry tells you when the footage spans several days.
- **Project** and an optional **sub-shoot**.
- **Camera** for each card, for example `Cam A`. *Same as last card* copies the previous one.
- **Whole card** or **Choose…**: pick clips by type (Video, RAW, Photos, Audio, Proxies), by shooting day or by folder. Sidecar and index files always come along.

A live preview shows exactly where each card will go, for example:

```
CloudFerry-Backup/2026.11.25 Brand Film/Day 2/Cam A/PRIVATE/M4ROOT/CLIP/…
```

- The card's own folder structure is kept underneath.
- A second card from the same camera goes into `Cam A/Card 2`, so two cards never mix.
- Re-insert a card you backed up before and the window fills itself in. Only new files are uploaded.
- If an upload would replace a different file already in Drive, the old copy is moved to `_CloudFerry-replaced` instead of being lost.
- Click **Start backup** (or press Return).
- Prefer another layout? **Settings → Card backups** has *Date Project / Shoot / Camera* (default), *Project / Date Shoot / Camera* and **Classic: CardName_date** (the folders from CloudFerry 1.3), or you can edit the template.

The first time you back up a card, macOS asks whether CloudFerry may access files on removable volumes: click **Allow**. CloudFerry only reads the card; it never changes or deletes anything on it.

Not a camera card? Drag any folder or file onto the CloudFerry window, the Dock icon, or a folder in **Browse**.

## 4. Let it run

- Many files upload at once. CloudFerry retries when the network drops and keeps the Mac awake, so it's fine to leave it overnight.
- Need the bandwidth for something else? The **Speed** menu (Transfers header or menu bar) limits the speed or pauses the queue, right away.
- Pulled a card out too early? The task waits for that card. Plug it back in and it continues without re-sending finished files.
- Google allows about 750 GB of uploads per account per day. CloudFerry pauses uploads to that account at the limit and continues by itself, usually within 24 hours.
- When the whole queue is finished you get one **All done** summary: how much moved, how long it took, which cards are safe to format, and anything that needs attention.

## 5. Format the card once it says Verified · safe to format

Every backup is checked against Drive when it finishes. **Verified · safe to format** only appears when the **whole card** was uploaded and the **latest check passed**.

- A card where you chose only some clips shows **Partly backed up** instead.
- If the card was unplugged before the check, the task says **Insert card to verify** and checks by itself when you plug it back in.
- If a check finds differences, it says so. Don't format that card; retry the task first.

## 6. Browse and download

Open **Browse** to see your Drive like Finder: thumbnails, Quick Look (Space), folder sizes, **Shared with me** and **Open shared link…**.
Drag files or folders to Finder to download them (no zip files), or right-click → *Download to…*.

---

Something not working? See [Troubleshooting](setup-google.md#troubleshooting), or in CloudFerry open **Help / About → Copy diagnostics**, then **Report a problem** and paste it into the form.

---

<a id="中文"></a>

# 中文：CloudFerry 开始使用

CloudFerry 把相机储存卡和文件夹直接备份到 Google Drive，很多文件同时上传；也可以像访达一样浏览、下载网盘里的文件。不会先拷到本机，所以电脑空间不够也没关系。

## 1. 安装

1. 从 [最新版本](https://github.com/brendanc321/CloudFerry/releases/latest) 下载 **`CloudFerry-x.y.z-arm64.dmg`**。
2. 打开后把 **CloudFerry** 拖进「应用程序」。如果直接在安装盘里打开，CloudFerry 会提出把自己移到「应用程序」。
3. **第一次打开**：CloudFerry 免费开源，但没有经过苹果公证（公证需要付费开发者账号），所以 macOS 第一次会拦下它：
   - 先打开一次 CloudFerry，macOS 提示无法验证时点 **完成**。
   - 打开 **系统设置 → 隐私与安全性**，往下找到「已阻止 CloudFerry…」，点 **仍要打开** 并确认。
   - *或者* 在终端里运行一次：
     ```bash
     xattr -dr com.apple.quarantine /Applications/CloudFerry.app
     ```

需要 macOS 13 或更新版本、Apple 芯片的 Mac。rclone 已经内置。

## 2. 连接 Google Drive

第一次打开 CloudFerry 会出现一个简短的设置向导：

1. **语言和教程**：先从 9 种语言里选一种（你 Mac 的语言标着「推荐」），再翻几张功能介绍卡片。以后在「帮助 → 查看教程…」可以再看，语言在「设置 → 语言」里改。
2. **选择连接方式**：
   - **快速开始**（约 1 分钟）：在浏览器里登录 Google 就能用。用的是 rclone 内置的公用通道，所有 rclone 用户共用，所以会被 Google 限速，也随时可能被停用。适合先试用、传少量文件。
   - **你自己的 Google 通道**（约 5 分钟，免费，大量备份推荐）：跟着 App 里的清单做。这个通道只有你在用，上传又快又稳。详见 [设置自己的 Google 通道](setup-google.md#中文)。
3. **登录**：浏览器会打开 Google 登录页；没弹出来的话，在 CloudFerry 里点 **打开** 或 **拷贝链接**。等了一分钟还没好，**卡住了？** 提示会自动展开；**取消登录** 会停止等待。
4. **已连接**：CloudFerry 先测试连接，通过了才显示已连接，并显示连上的是哪个 Google 账号。
5. **备份文件夹**：选好网盘里放备份的文件夹（默认 `CloudFerry-Backup`），不存在的话第一次备份时会自动建好。

关掉了向导，或者以后想重新连接：菜单 **CloudFerry → 设置 Google Drive…**，或者「我的网盘」页。可以先用快速开始，以后在 **我的网盘 → 用我自己的通道…** 切换；网盘里的文件、备份文件夹、队列和历史记录都不受影响。

## 3. 备份相机储存卡

插上储存卡，会出现 **备份储存卡** 窗口（也可以在「传输队列」页点这张卡旁边的 **备份…**，或者把卡拖进窗口）。

- **拍摄日期**：自动读取片段的拍摄时间；素材跨了好几天会提示你。
- **项目**，以及可选的 **子场次**。
- 每张卡的 **机位**，比如 `Cam A`；**同上一张卡** 可以直接沿用。
- **整张卡** 或 **挑选…**：按类型（视频、RAW、照片、音频、代理文件）、按拍摄日或按文件夹挑片段；附属文件和卡的索引文件会自动带上。

窗口里会实时显示每张卡最后放在哪里，比如：

```
CloudFerry-Backup/2026.11.25 品牌片/第二天/Cam A/PRIVATE/M4ROOT/CLIP/…
```

- 卡里原来的目录结构原样保留。
- 同一机位的第二张卡放进 `Cam A/Card 2`，两张卡不会混在一起。
- 以前备份过的卡再插上，窗口会自动填好，只上传新拍的文件。
- 如果上传会替换网盘里一个不同的同名文件，旧文件会先挪到 `_CloudFerry-replaced`，不会丢。
- 点 **开始备份**（或按回车）。
- 想换一种文件夹结构：**设置 → 储存卡备份** 里有「日期 项目 / 子场次 / 机位」（默认）、「项目 / 日期 子场次 / 机位」和 **「经典：卡名_日期」**（CloudFerry 1.3 的文件夹），也可以自己改模板。

第一次备份储存卡时，macOS 会问 CloudFerry 能否访问「可移除的宗卷」上的文件，点 **允许**。CloudFerry 只读取储存卡，绝不会改动或删除卡里的任何东西。

不是相机储存卡？把任何文件夹或文件拖进 CloudFerry 窗口、Dock 图标，或者「浏览网盘」里的某个文件夹就行。

## 4. 挂机上传

- 很多文件同时上传；断网会自动重试，Mac 不会睡着，可以整夜挂机。
- 想把网速让给别的事情：传输队列顶部或菜单栏的 **速度** 菜单可以限速或暂停队列，立即生效。
- 卡拔早了？任务会等这张卡；插回去接着传，已传完的不重传。
- Google 每个账号每天大约能上传 750 GB。到了上限，CloudFerry 会暂停往这个账号上传，之后自动继续，一般在 24 小时内。
- 整个队列传完会出现一张 **全部完成** 总结：传了多少、用时多久、哪些卡可以放心格式化、哪些需要处理。

## 5. 显示「已校验 · 可放心格式化」后再格式化储存卡

每次备份传完都会和网盘核对一遍。只有 **整张卡** 都上传了、而且 **最近一次校验通过**，才会显示 **已校验 · 可放心格式化**。

- 只挑了部分片段的卡会显示 **只备份了一部分**。
- 校验前卡已经拔掉的话，任务会显示 **插卡后校验**，插回去自动校验。
- 校验发现差异会明确告诉你。这样的卡先别格式化，重试任务。

## 6. 浏览和下载

打开 **浏览网盘**，像访达一样看你的网盘：缩略图、空格键预览、文件夹大小、**与我共享** 和 **打开分享链接…**。把文件或文件夹拖到访达里就是下载（不会变成一堆 zip），也可以右键 → **下载到…**。

---

遇到问题？看 [常见问题排查](setup-google.md#常见问题排查)，或者在 CloudFerry 里打开 **帮助 / 关于 → 拷贝诊断信息**，再点 **报告问题**，粘贴到表单里。
