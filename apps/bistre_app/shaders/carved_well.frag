#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uRadius;
uniform float uDepth;
uniform vec4 uTopColor;
uniform vec4 uBottomColor;
uniform vec4 uShadowColor;
uniform vec4 uLipColor;

out vec4 fragColor;

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
  vec2 pos = FlutterFragCoord().xy;
  vec2 halfSize = uSize * 0.5;
  float r = min(uRadius, min(halfSize.x, halfSize.y));
  vec2 p = pos - halfSize;

  float d = sdRoundBox(p, halfSize, r);
  float mask = clamp(0.5 - d, 0.0, 1.0);
  if (mask <= 0.001) {
    fragColor = vec4(0.0);
    return;
  }

  // Analytical directional inner shadow cast from the carved upper and side walls.
  float depth = clamp(uDepth, 0.0, 1.5);
  float depthGain = smoothstep(0.0, 0.05, depth);
  float dWall = sdRoundBox(p - vec2(0.0, 2.0 * depth), halfSize, r);
  float wallShade = (1.0 - smoothstep(0.0, max(0.001, 6.2 * depth), -dWall)) * uShadowColor.a;

  // Tight ambient-occlusion crease directly under the milled upper rim.
  float dCrease = sdRoundBox(p - vec2(0.0, 0.75 * depth), halfSize, r);
  float creaseShade = (1.0 - smoothstep(0.0, max(0.001, 2.0 * depth), -dCrease)) * (uShadowColor.a * 0.75);

  float shade = clamp(wallShade + creaseShade, 0.0, 0.85) * depthGain;

  // Subtle luminous catch-lip along the lower curved inner wall.
  float vFrac = clamp(pos.y / max(uSize.y, 1.0), 0.0, 1.0);
  float innerRim = 1.0 - smoothstep(0.0, 1.6, -d);
  float bottomWeight = smoothstep(0.58, 1.0, vFrac);
  float lipAmt = innerRim * bottomWeight * uLipColor.a * depthGain;

  // Overlay mode (`uTopColor.a <= 0.01`): paint transparent interior with premultiplied
  // carved shadow + catch-lip over arbitrary (including opaque) children.
  if (uTopColor.a <= 0.01) {
    vec3 overlayRgb = uShadowColor.rgb * shade * (1.0 - lipAmt) + uLipColor.rgb * lipAmt;
    float overlayAlpha = clamp(shade + lipAmt * (1.0 - shade), 0.0, 1.0) * mask;
    fragColor = vec4(overlayRgb * mask, overlayAlpha);
    return;
  }

  vec3 baseRgb = mix(uTopColor.rgb, uBottomColor.rgb, smoothstep(0.0, 1.0, vFrac));
  vec3 rgb = mix(baseRgb, uShadowColor.rgb, shade);
  rgb = mix(rgb, uLipColor.rgb, lipAmt);
  fragColor = vec4(rgb * mask, mask);
}
