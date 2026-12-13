// Faint seasonal scenery behind the dashboard: a tinted glow up top and a few
// drifting shapes. CSS-only, never takes taps, and sits below every card.
const SCENES = [
  { glyph: "❄️", tint: "#38bdf8", rises: false }, // January
  { glyph: "💗", tint: "#f472b6", rises: true },
  { glyph: "☘️", tint: "#2ea052", rises: false },
  { glyph: "💧", tint: "#60a5fa", rises: false },
  { glyph: "🌸", tint: "#f9a8d4", rises: false },
  { glyph: "✨", tint: "#fbbf24", rises: true },
  { glyph: "🎆", tint: "#818cf8", rises: true },
  { glyph: "🫧", tint: "#22d3ee", rises: true },
  { glyph: "🍃", tint: "#84cc16", rises: false },
  { glyph: "🍂", tint: "#f97316", rises: false },
  { glyph: "🍁", tint: "#d97706", rises: false },
  { glyph: "❄️", tint: "#c6ff5e", rises: false }, // December
];

// fixed values rather than random ones, so server and client render alike
const PARTICLES = [
  { left: 4, size: 18, seconds: 26, delay: 3 },
  { left: 14, size: 12, seconds: 34, delay: 19 },
  { left: 27, size: 15, seconds: 30, delay: 11 },
  { left: 39, size: 11, seconds: 38, delay: 27 },
  { left: 52, size: 17, seconds: 28, delay: 7 },
  { left: 63, size: 12, seconds: 36, delay: 31 },
  { left: 74, size: 16, seconds: 32, delay: 15 },
  { left: 86, size: 11, seconds: 40, delay: 1 },
  { left: 95, size: 14, seconds: 29, delay: 22 },
];

export function MonthBackdrop({ month }: { month: string }) {
  const scene = SCENES[Number(month.slice(5, 7)) - 1];
  return (
    <div aria-hidden="true" className="pointer-events-none fixed inset-0 -z-10 overflow-hidden">
      <div
        className="absolute inset-x-0 top-0 h-80 opacity-15"
        style={{ background: `radial-gradient(ellipse at top, ${scene.tint}, transparent 70%)` }}
      />
      {PARTICLES.map((p) => (
        <span
          key={p.left}
          className="absolute top-0 opacity-25 motion-reduce:hidden"
          style={{
            left: `${p.left}%`,
            fontSize: p.size,
            // a negative delay starts each one partway, so none wait offscreen
            animation: `mm-drift ${p.seconds}s linear -${p.delay}s infinite ${scene.rises ? "reverse" : "normal"}`,
          }}
        >
          {scene.glyph}
        </span>
      ))}
    </div>
  );
}
