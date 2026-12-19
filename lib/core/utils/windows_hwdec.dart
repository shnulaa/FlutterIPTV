/// DXVA2 may be unavailable to libmpv's embedded ANGLE renderer. Try D3D11
/// surfaces before falling back to software, without forcing a CPU copy.
String windowsHwdec(String preference, {required bool software}) {
  if (software) return 'no';
  return switch (preference) {
    'dxva2' => 'dxva2,d3d11va',
    'd3d11va' || 'auto-copy' => preference,
    _ => 'auto-safe',
  };
}
