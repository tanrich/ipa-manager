# IPA Manager

iOS IPA 注入工具，使用 pnpm monorepo 管理。

## 项目结构

```
packages/
  video-hook/   # iOS 视频 Hook dylib（m3u8 嗅探 + 下载）
```

## 使用

```bash
# 安装依赖
pnpm install

# 编译 dylib (arm64)
pnpm --filter @ipa-manager/video-hook build

# 编译 dylib (arm64 + arm64e)
pnpm --filter @ipa-manager/video-hook build:both
```

## 要求

- Xcode Command Line Tools（用于 clang 交叉编译）
- iOS SDK（最低 13.0）
- pnpm
