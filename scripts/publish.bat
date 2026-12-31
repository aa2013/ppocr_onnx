rem 直连官方 pub.dev 发布；国内镜像不支持上传，需覆盖 PUB_HOSTED_URL
rem --server 参数在 Dart 3.14 已移除，上传地址只认 PUB_HOSTED_URL
set PUB_HOSTED_URL=https://pub.dev
dart pub publish
