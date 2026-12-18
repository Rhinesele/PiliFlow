<div align="center">
    <img width="200" height="200" src="assets/images/logo/logo.png">
</div>

<div align="center">
    <h1>PiliFlow</h1>

基于 [PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus) 的个人修改版

使用 Flutter 开发的 Bilibili 第三方客户端

</div>

<br/>

## 简介

PiliFlow 是基于 [PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus) 的个人修改版，主要面向 Android，使用 Flutter 开发。除仓库自身的改动外，其余功能与上游基本一致。

> 本项目与哔哩哔哩官方无关，所使用的 API 来自公开接口。请遵守当地法律法规和平台规则，自行承担使用风险。

## 本仓库的特色改动

- **竖屏刷视频**：类抖音的全屏上下滑视频流，带播放器池预加载；低配设备自动使用单路播放。
- **UP 主投稿模式**：在竖屏视频上左滑，可切换到只刷当前 UP 主投稿的模式；顶部显示“某UP主的更多投稿 (x/x)”，点击后从底部弹出该 UP 主的投稿列表。点击列表中的视频可直接切换播放。
- **竖屏后台播放**：与详情页共用“后台播放”开关。开启后竖屏进入后台继续播放；关闭后进入后台暂停、回到前台恢复。另有“后台画中画”开关。
- **评论区联动**：评论区打开时竖屏视频按比例上移避免遮挡，支持评论置顶。
- **其他**：应用名、图标和关于页标识；更新检查已改为读取本仓库的 GitHub Releases。
- **竖屏播放模式**：暂停、循环当前视频、自动连播等模式可在竖屏播放设置中切换。

## 下载与安装

- 优先从本仓库的 [Releases](https://github.com/Rhinesele/PiliFlow/releases) 下载安装包。
- 也可以在 GitHub Actions 的 **Build** 工作流中手动触发构建，从对应运行记录下载 Actions 产物。
- 仅为 Android 平台提供构建；APK 按 ABI 拆分，请选择与设备匹配的架构（通常是 `arm64-v8a`）。

> 说明：PiliFlow 与官方 PiliPlus 的包名不同，可以同时安装、互不覆盖，**无需卸载官方版**；两者的应用数据相互独立。同为 PiliFlow 的不同版本可以直接升级。

## 构建

推荐直接使用 GitHub Actions：

1. 打开仓库的 **Actions → Build**。
2. 点击 **Run workflow**，选择需要构建的平台。
3. 构建完成后下载 Actions 产物或查看自动创建的 Release。

本地构建需要 Flutter `3.47.6`、Android SDK 与兼容的 JDK。版本号由 `lib/scripts/build.ps1` 在构建时注入，**不要**把 CI 注入的版本号提交回 `pubspec.yaml`；具体步骤和签名配置请参考 `.github/workflows/build.yml` 与 `lib/scripts/build.ps1`。

## 更新检查

- 启动时会自动检查更新；也可以在 **设置 → 关于** 中手动检查。
- 更新检查读取的是本仓库的 **GitHub Releases**，用应用版本与最新 Release 的标签版本比较。
- 只有在 GitHub 上**已发布且版本高于当前应用**的 Release 才会提示更新。仅本地编译、或只上传了 Actions 产物而没有发布 Release 时，不会产生更新提示。
- 在更新弹窗中选择“不再提醒”会关闭启动时的自动检查，之后仍可手动检查。

## 声明与许可

- 本项目基于开源项目修改，仅用于学习与测试，请于下载后 24 小时内删除。
- 上游项目：[bggRGjQaUbCoE/PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus)
- 更早来源：[orz12/PiliPalaX](https://github.com/orz12/PiliPalaX)、[guozhigq/pilipala](https://github.com/guozhigq/pilipala)
- 本项目采用 [GPL-3.0](LICENSE) 许可证。
- 感谢 bilibili-API-collect、media-kit，以及 PiliPlus / PiliPalaX / pilipala 的作者与贡献者。
