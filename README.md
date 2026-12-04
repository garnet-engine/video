# garnet-video

Video-only playback binding decoded `Kino::Video::Frame`s (`NV12`, `I420`, or `RGBA8`) into standard Garnet textures (`Garnet::Graphics::Texture` / `TextureRegion` via `StreamingTexture`) for fullscreen playback or 2D/3D render-to-texture materials.

## Architecture

- **Decoding & Hardware Acceleration live in `kino` / `kino-hw` / `kino-h264`**: `Garnet::Video::KinoSource` delegates container demuxing and codec decoding (Apple VideoToolbox hardware decode with transparent pure-Crystal H.264 software fallback) to `Kino::Video::Decoder` over Crystal `IO` streams.
- **Video-only**: Audio decoding and playback belong to `garnet-audio` / `Kino::Audio`.
- **Texture Binding (`FrameTexture` + `YuvShader`)**: Binds any `Kino::Video::Frame` directly into a double-buffered `Garnet::Graphics::StreamingTexture` usable fullscreen or on any sprite/mesh `Garnet::Graphics::Material`, and provides cross-platform MSL/WGSL/GLSL NV12 YUV→RGB fragment shaders (`Garnet::Video::YuvShader`) for GPU render-to-texture passes.
