// In-page quality probe for quality.spec.ts. `installQualityProbe` is serialized into the viewer
// page with page.evaluate, so it must stay self-contained (no imports, no outer variables).
//
// It rebuilds the app's text test pattern (mac/DualDesk/Streaming/TextTestPattern.swift) from the
// planes the app dumped (`layout.json`, `static.y`, `strip.y`, fetched from `base`), draws the
// received video frames 1:1 to a canvas, reads each frame's index from its barcode and compares the
// frame with its reference.
//
// Comparison: luma only, in display values (0...255). The decoded frame's luma is
// 0.2126 R + 0.7152 G + 0.0722 B of the canvas pixels (the pattern is gray, so R = G = B up to
// codec noise). The reference's video-range luma is mapped to display values through the 16 flat
// calibration patches in the frame's top strip (piecewise linear), which absorbs the browser's
// range and transfer handling. Metrics per region:
//   psnr  10 log10(255^2 / MSE)
//   ssim  mean SSIM over 8x8 windows, stride 4, C1 = (0.01*255)^2, C2 = (0.03*255)^2
//   mae   mean absolute error (display levels)
//   bad   % of pixels off by more than 24 levels (about 10%): strokes visibly wrong
// Regions: full (everything below the strip), static (document), scroll (code scrolling 2 px per
// frame), churn (text replaced every frame).

export type RegionMetrics = { psnr: number; ssim: number; mae: number; bad: number };
export type SampleResult = {
  frame: number;
  width: number;
  height: number;
  barcodeContrast: number;
  calibration: number[];
  full: RegionMetrics;
  static: RegionMetrics;
  scroll: RegionMetrics;
  churn: RegionMetrics;
  ms: number;
};

export function installQualityProbe(): void {
  type Layout = {
    width: number; height: number; stripHeight: number; barcodeX: number; barcodeY: number; blockSize: number;
    barcodeBits: number; patchX: number; patchLevels: number[]; rightX: number; stripWidth: number; stripPeriod: number;
    scrollTop: number; scrollBottom: number; churnBottom: number; scrollSpeed: number; churnStep: number; documentRight: number;
  };
  let L: Layout;
  let staticPlane: Uint8Array;
  let stripPlane: Uint8Array;
  let ref: Uint8Array;
  let canvas: HTMLCanvasElement | null = null;
  let ctx: CanvasRenderingContext2D | null = null;

  function compose(f: number): Uint8Array {
    const W = L.width, H = L.height, P = L.stripPeriod, SW = L.stripWidth, RX = L.rightX;
    ref.set(staticPlane);
    const so = (f * L.scrollSpeed) % P, co = (f * L.churnStep) % P;
    for (let r = L.scrollTop; r < H; r++) {
      const src = r < L.scrollBottom ? (r - L.scrollTop + so) % P : (r - L.scrollBottom + co) % P;
      ref.set(stripPlane.subarray(src * SW, src * SW + SW), r * W + RX);
    }
    const v = f & 0xffff;
    for (let k = 0; k < L.barcodeBits + 2; k++) {
      const on = k === 0 ? true : k === 1 ? false : ((v >> (L.barcodeBits - 1 - (k - 2))) & 1) === 1;
      const x0 = L.barcodeX + k * L.blockSize;
      if (x0 + L.blockSize > W) break;
      for (let r = L.barcodeY; r < Math.min(H, L.barcodeY + L.blockSize); r++) ref.fill(on ? 235 : 16, r * W + x0, r * W + x0 + L.blockSize);
    }
    return ref;
  }

  function checksum(f: number): string {
    const y = compose(f);
    let h = 0x811c9dc5;
    for (let i = 0; i < y.length; i++) h = Math.imul(h ^ y[i], 0x01000193) >>> 0;
    return h.toString(16).padStart(8, "0");
  }

  function region(dec: Float32Array, refDisp: Float32Array, W: number, x0: number, x1: number, y0: number, y1: number) {
    let se = 0, ae = 0, bad = 0, n = 0;
    for (let y = y0; y < y1; y++) {
      for (let x = x0, i = y * W + x0; x < x1; x++, i++) {
        const e = dec[i] - refDisp[i];
        const a = e < 0 ? -e : e;
        se += e * e; ae += a; if (a > 24) bad++; n++;
      }
    }
    const C1 = (0.01 * 255) ** 2, C2 = (0.03 * 255) ** 2;
    let ssum = 0, cnt = 0;
    for (let y = y0; y + 8 <= y1; y += 4) {
      for (let x = x0; x + 8 <= x1; x += 4) {
        let sa = 0, sb = 0, saa = 0, sbb = 0, sab = 0;
        for (let yy = 0; yy < 8; yy++) {
          let i = (y + yy) * W + x;
          for (let xx = 0; xx < 8; xx++, i++) {
            const a = dec[i], b = refDisp[i];
            sa += a; sb += b; saa += a * a; sbb += b * b; sab += a * b;
          }
        }
        const ma = sa / 64, mb = sb / 64;
        const va = saa / 64 - ma * ma, vb = sbb / 64 - mb * mb, cov = sab / 64 - ma * mb;
        ssum += ((2 * ma * mb + C1) * (2 * cov + C2)) / ((ma * ma + mb * mb + C1) * (va + vb + C2));
        cnt++;
      }
    }
    const mse = se / n;
    return {
      psnr: mse > 0 ? 10 * Math.log10((255 * 255) / mse) : 99,
      ssim: cnt ? ssum / cnt : 1,
      mae: ae / n,
      bad: (bad / n) * 100,
    };
  }

  (window as any).__quality = {
    async load(base: string): Promise<{ checksum1: string; checksum4321: string }> {
      L = await (await fetch(base + "layout.json")).json();
      staticPlane = new Uint8Array(await (await fetch(base + "static.y")).arrayBuffer());
      stripPlane = new Uint8Array(await (await fetch(base + "strip.y")).arrayBuffer());
      ref = new Uint8Array(L.width * L.height);
      return { checksum1: checksum(1), checksum4321: checksum(4321) };
    },

    /** Waits for the next presented frame, then measures it; null if its barcode is unreadable. */
    async sample(): Promise<any> {
      const video = document.getElementById("screen") as HTMLVideoElement;
      await new Promise<void>((resolve) => (video as any).requestVideoFrameCallback(() => resolve()));
      const t0 = performance.now();
      const W = video.videoWidth, H = video.videoHeight;
      if (W !== L.width || H !== L.height) return { mismatch: `${W}x${H}` };
      if (!canvas) {
        canvas = document.createElement("canvas");
        canvas.width = W; canvas.height = H;
        ctx = canvas.getContext("2d", { willReadFrequently: true })!;
      }
      ctx!.drawImage(video, 0, 0, W, H);
      const px = ctx!.getImageData(0, 0, W, H).data;
      const dec = new Float32Array(W * H);
      for (let i = 0, j = 0; i < dec.length; i++, j += 4) dec[i] = 0.2126 * px[j] + 0.7152 * px[j + 1] + 0.0722 * px[j + 2];

      const blockMean = (x0: number, y0: number) => {
        let s = 0;
        for (let y = y0 + 6; y < y0 + L.blockSize - 6; y++) for (let x = x0 + 6; x < x0 + L.blockSize - 6; x++) s += dec[y * W + x];
        return s / ((L.blockSize - 12) * (L.blockSize - 12));
      };
      const white = blockMean(L.barcodeX, L.barcodeY), black = blockMean(L.barcodeX + L.blockSize, L.barcodeY);
      if (white - black < 100) return null;
      let f = 0;
      for (let k = 0; k < L.barcodeBits; k++) {
        const m = blockMean(L.barcodeX + (k + 2) * L.blockSize, L.barcodeY);
        const margin = Math.abs(m - (white + black) / 2);
        if (margin < (white - black) * 0.3) return null; // a block between two frames' values
        f = (f << 1) | (m > (white + black) / 2 ? 1 : 0);
      }

      // Calibration: measured display value of each patch level, then a 256-entry map.
      const cal = L.patchLevels.map((_, k) => blockMean(L.patchX + k * L.blockSize, L.barcodeY));
      const lut = new Float32Array(256);
      for (let y = 0; y < 256; y++) {
        const lv = L.patchLevels;
        if (y <= lv[0]) { lut[y] = cal[0]; continue; }
        if (y >= lv[lv.length - 1]) { lut[y] = cal[cal.length - 1]; continue; }
        let k = 0;
        while (lv[k + 1] < y) k++;
        lut[y] = cal[k] + ((cal[k + 1] - cal[k]) * (y - lv[k])) / (lv[k + 1] - lv[k]);
      }
      const y = compose(f);
      const refDisp = new Float32Array(W * H);
      for (let i = 0; i < refDisp.length; i++) refDisp[i] = lut[y[i]];

      const top = L.stripHeight;
      return {
        frame: f, width: W, height: H,
        barcodeContrast: Math.round(white - black),
        calibration: cal.map((v) => Math.round(v * 10) / 10),
        full: region(dec, refDisp, W, 0, W, top, H),
        static: region(dec, refDisp, W, 0, L.documentRight, top, H),
        scroll: region(dec, refDisp, W, L.rightX, W, L.scrollTop, L.scrollBottom),
        churn: region(dec, refDisp, W, L.rightX, W, L.scrollBottom, L.churnBottom),
        ms: Math.round(performance.now() - t0),
      };
    },
  };
}
