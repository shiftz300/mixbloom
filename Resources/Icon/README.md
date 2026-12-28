# MixBloom icon

The source artwork was supplied by the user. The built-in ImageGen tool extracted the transparent template in `Mark.png`. The build uses only its alpha channel. `scripts/Icon.swift` renders both appearances from this one mask, with flat black and white fills, transparent margins and antialiased contours.

The final template prompt was

> Edit the uploaded MixBloom image into a pure one-color template glyph for a native macOS icon. Remove the entire rounded square tile and white outside. Isolate ONLY the striped double mountain M and its lower horizontal fading reflections, flat solid BLACK ink on transparent background. NO shadow, NO glow, NO tint, no bevel, NO paper, no background, no grain, no transparent horizontal smudges. Center the intact silhouette, no clipping, in a square image. Every line must be horizontal, razor sharp, with pure transparent gaps and opaque black bars. Preserve the EXACT existing symmetrical mark, angles, vertical placement, width, two triangular peaks, triangular cut-outs, center line, lower thinning reflected striped V legs. The reflection fades by the stripes getting progressively thinner, never by reducing opacity. Just a black stencil in every stripe. No alteration to the logo design, no extra elements, no text.

The application uses `MixBloom.icns` as its default file icon and `MixBloomLight.icns` for light appearance at runtime. The menu bar uses system speaker symbols.
