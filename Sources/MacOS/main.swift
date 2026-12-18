import CodaCore

#if os(macOS)
// 分轨引擎注入（StemKit/MLX）；metallib 缺失时明确降级，不影响播放。
AIStemEngineSetup.install()
CodaApp.main()
#endif
