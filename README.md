# libbox-android

[![](https://jitpack.io/v/singbox-libbox/libbox-android.svg)](https://jitpack.io/#singbox-libbox/libbox-android)

Prebuilt Android `libbox.aar` (GitHub Releases + JitPack Maven) distribution for [sing-box](https://github.com/SagerNet/sing-box).

## Current Release

- **sing-box version**: `v1.14.10`
- **Maven / JitPack version**: `1.14.10`
- **Supported ABIs**: `arm64-v8a`, `armeabi-v7a`, `x86_64`, `x86` (`minSdk 24`)

## Gradle / JitPack Usage

Add JitPack to your `settings.gradle.kts` (or `settings.gradle`):

```kotlin
dependencyResolutionManagement {
    repositories {
        maven("https://jitpack.io")
    }
}
```

Then add the dependency in your module's `build.gradle.kts`:

```kotlin
dependencies {
    implementation("com.github.singbox-libbox:libbox-android:1.14.10")
}
```

Or in Groovy `build.gradle`:

```groovy
dependencies {
    implementation 'com.github.singbox-libbox:libbox-android:1.14.10'
}
```

> `libbox.aar` (>100 MB) and `libbox-sources.jar` are hosted on [GitHub Releases](https://github.com/singbox-libbox/libbox-android/releases) instead of being committed to Git. During JitPack builds, Gradle automatically downloads them from the matching release and verifies their SHA-256 checksums.

## Automated Release (GitHub Actions)

本仓库提供 `.github/workflows/release.yml`（`Build and Release Libbox`），支持每日定时自动同步 `SagerNet/sing-box` 最新正式版 Release，也支持手动指定 tag 编译全架构 `libbox.aar`（`arm64-v8a` / `armeabi-v7a` / `x86_64` / `x86`，`minSdk 24`）、更新 `build.gradle` / `README.md`、打 tag、发布 GitHub Release 并自动触发校验 JitPack 构建。

### 方式一：定时自动同步
- 每日 `20:00 UTC`（北京时间次日 `04:00`）自动查询 `SagerNet/sing-box` 最新正式版 Release；若本仓库尚未发布该版本则自动编译发版，已发布则直接跳过。

### 方式二：GitHub 网页端手动触发
1. 打开仓库页面的 **Actions** → 左侧选择 **Build and Release Libbox**。
2. 点击右上角 **Run workflow**。
3. 在 `sing_box_tag` 输入框填写目标 `sing-box` tag（例如 `v1.14.10` 或 `1.14.10`；留空则自动拉取最新正式版）。
4. 如需重新编译并覆盖当前仓库已存在的同名 tag / Release，勾选 `overwrite`。
5. 点击 **Run workflow** 开始构建。

### 方式三：GitHub CLI (`gh`) 触发
```bash
# 指定版本编译发布
gh workflow run release.yml -f sing_box_tag=v1.14.10

# 自动同步最新正式版
gh workflow run release.yml

# 覆盖已有同名 tag / Release
gh workflow run release.yml -f sing_box_tag=v1.14.10 -f overwrite=true
```

## Rebuilding Locally

Requires Go (matching `sing-box/go.mod`), OpenJDK 17, and Android SDK + NDK `r28` (`28.0.13004108`):

```bash
./scripts/build_android.sh /path/to/sing-box 1.14.10 /tmp/libbox-release
```

For a faster single-ABI local build (e.g. `arm64-v8a` only), set `LIBBOX_PLATFORMS`:

```bash
LIBBOX_PLATFORMS=android/arm64 ./scripts/build_android.sh /path/to/sing-box 1.14.10 /tmp/libbox-release
```

## Related Projects

- **[libbox-apple](https://github.com/singbox-libbox/libbox-apple)**: Prebuilt Apple `Libbox.xcframework` (`macOS`, `iOS`, `tvOS`) Swift Package distribution for sing-box.
- **[ClashSingApp](https://github.com/clash-sing/clash_sing_app)**: A high-performance cross-platform proxy client developed with Flutter and powered by sing-box, featuring Clash config support.
- **[flutter_sing_box](https://github.com/clash-sing/flutter_sing_box)**: The specialized Flutter plugin for sing-box integration, providing efficient kernel communication.

## License

See [LICENSE](./LICENSE).
