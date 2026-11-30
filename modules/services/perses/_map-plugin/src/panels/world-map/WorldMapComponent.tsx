import { FocusEvent, MouseEvent, ReactElement, useMemo, useRef, useState } from "react";
import { worldMapCountries } from "../../generated/world-map";
import {
  WorldMapDetail,
  WorldMapPlottedPoint,
  WorldMapPoint,
  WorldMapProps,
  WorldMapQuerySettings,
  WorldMapSeries,
} from "./world-map-types";

const DEFAULT_COLOR = "#ff9800";
const BYTE_UNITS = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];

interface Hover {
  point: WorldMapPlottedPoint;
  x: number;
  y: number;
  flipX: boolean;
  flipY: boolean;
}

function finiteNumber(value: unknown): number | undefined {
  if (typeof value !== "string" && typeof value !== "number") return undefined;
  const number = Number(value);
  return Number.isFinite(number) ? number : undefined;
}

function validPoint(point: WorldMapPoint): boolean {
  return Number.isFinite(point.latitude) && Number.isFinite(point.longitude) &&
    point.latitude >= -90 && point.latitude <= 90 &&
    point.longitude >= -180 && point.longitude <= 180;
}

function latestValue(series: WorldMapSeries): number | undefined {
  return finiteNumber([...series.values].reverse().find(([, value]) => value !== null)?.[1]);
}

function pointLabel(point: WorldMapPoint): string {
  return point.label ?? `${point.latitude.toFixed(2)}, ${point.longitude.toFixed(2)}`;
}

function formatBytes(value: number, decimals: number): string {
  let scaled = value;
  let unit = 0;
  while (Math.abs(scaled) >= 1024 && unit < BYTE_UNITS.length - 1) {
    scaled /= 1024;
    unit += 1;
  }
  return `${scaled.toFixed(unit === 0 ? 0 : decimals)} ${BYTE_UNITS[unit]}`;
}

function formatDetail(value: number, settings: WorldMapQuerySettings): string {
  switch (settings.unit) {
    case "bytes":
      return formatBytes(value, settings.decimals ?? 1);
    case "timestamp":
      return new Date(value * 1000).toLocaleString();
    default:
      return value.toLocaleString(undefined, { maximumFractionDigits: settings.decimals ?? 0 });
  }
}

export function WorldMapComponent({ queryResults, spec }: WorldMapProps): ReactElement {
  const points = useMemo(() => {
    const latitudeLabel = spec.latitudeLabel ?? "latitude";
    const longitudeLabel = spec.longitudeLabel ?? "longitude";
    const labelLabel = spec.labelLabel ?? "label";
    const valueMode = spec.valueMode ?? "timestamp";
    const groupLabel = spec.groupLabel;
    const querySettings = new Map(
      (spec.querySettings ?? []).map((settings) => [settings.queryIndex, settings]),
    );
    // Several queries describe one location -- when it was last seen, how many
    // files, how many bytes -- so series are folded onto a shared key rather
    // than each becoming a dot of its own at the same coordinates.
    const grouped = new Map<string, WorldMapPlottedPoint>();

    (queryResults ?? []).forEach((result, queryIndex) => {
      const settings = querySettings.get(queryIndex);
      for (const series of result.data?.series ?? []) {
        const labels = series.labels ?? {};
        const latitude = finiteNumber(labels[latitudeLabel]);
        const longitude = finiteNumber(labels[longitudeLabel]);
        if (latitude === undefined || longitude === undefined) continue;
        const value = latestValue(series);
        const key = (groupLabel === undefined ? undefined : labels[groupLabel]) ??
          `${latitude},${longitude}`;

        // Only the first query places dots, so it alone decides which
        // locations the time range covers; a later query can annotate one of
        // those dots but never resurrect a location the range excluded.
        if (queryIndex === 0 && !grouped.has(key)) {
          if (valueMode === "timestamp" && result.data?.timeRange &&
              (value === undefined || value * 1000 < result.data.timeRange.start.valueOf())) continue;
          grouped.set(key, {
            latitude,
            longitude,
            label: labels[labelLabel] ?? labels.city ?? labels.country ?? series.formattedName ?? series.name,
            color: labels.color,
            size: finiteNumber(labels.size) ?? (valueMode === "size" ? value : undefined),
            details: [],
          });
        }

        const point = grouped.get(key);
        if (point === undefined || settings?.name === undefined || value === undefined) continue;
        // One row per query: a second series landing on the same key would
        // otherwise repeat a row rather than say anything new.
        if (point.details.some((detail) => detail.name === settings.name)) continue;
        point.details.push({ name: settings.name, text: formatDetail(value, settings) });
      }
    });

    const configured: WorldMapPlottedPoint[] = (spec.points ?? [])
      .map((point) => ({ ...point, details: [] as WorldMapDetail[] }));
    return [...configured, ...grouped.values()].filter(validPoint);
  }, [queryResults, spec]);

  const container = useRef<HTMLDivElement>(null);
  const [hover, setHover] = useState<Hover | null>(null);

  // Positioned off the pointer rather than off the dot: the SVG is letterboxed
  // inside the panel, so its user units do not map onto the panel's pixels.
  const show = (point: WorldMapPlottedPoint, clientX: number, clientY: number): void => {
    const bounds = container.current?.getBoundingClientRect();
    if (bounds === undefined) return;
    const x = clientX - bounds.left;
    const y = clientY - bounds.top;
    setHover({ point, x, y, flipX: x > bounds.width * 0.6, flipY: y > bounds.height * 0.6 });
  };

  const graticule = [30, 60, 90, 120, 150, 210, 240, 270, 300, 330];
  const latitudes = [30, 60, 120, 150];

  return (
    <div
      ref={container}
      style={{ position: "relative", width: "100%", height: "100%", minHeight: 180, display: "grid", placeItems: "center", overflow: "hidden" }}
    >
      <svg viewBox="0 0 360 180" role="group" aria-label={`World map with ${points.length} points`} style={{ width: "100%", height: "100%", display: "block" }}>
        <rect width="360" height="180" rx="3" fill="#101923" />
        <g stroke="#8aa0b5" strokeOpacity="0.12" strokeWidth="0.35">
          {graticule.map((x) => <line key={`x-${x}`} x1={x} x2={x} y1="0" y2="180" />)}
          {latitudes.map((y) => <line key={`y-${y}`} x1="0" x2="360" y1={y} y2={y} />)}
        </g>
        <g fill="#536776" stroke="#8ba0ad" strokeWidth="0.25" strokeLinejoin="round" fillRule="evenodd">
          {worldMapCountries.map((country) => <path key={country.name} d={country.path}><title>{country.name}</title></path>)}
        </g>
        <g>
          {points.map((point, index) => {
            const x = point.longitude + 180;
            const y = 90 - point.latitude;
            const radius = Math.max(1.8, Math.min(7, point.size ?? 3.2));
            const color = point.color ?? DEFAULT_COLOR;
            const label = pointLabel(point);
            const summary = [label, ...point.details.map((detail) => `${detail.name}: ${detail.text}`)].join(" — ");
            return (
              <g key={`${point.latitude}-${point.longitude}-${label}-${index}`}>
                <circle cx={x} cy={y} r={radius * 2.1} fill={color} opacity="0.16" />
                <circle
                  cx={x}
                  cy={y}
                  r={radius}
                  fill={color}
                  stroke="#fff"
                  strokeOpacity="0.85"
                  strokeWidth="0.65"
                  tabIndex={0}
                  role="img"
                  aria-label={summary}
                  style={{ cursor: "default", outline: "none" }}
                  onMouseEnter={(event: MouseEvent<SVGCircleElement>) => show(point, event.clientX, event.clientY)}
                  onMouseMove={(event: MouseEvent<SVGCircleElement>) => show(point, event.clientX, event.clientY)}
                  onMouseLeave={() => setHover(null)}
                  onFocus={(event: FocusEvent<SVGCircleElement>) => {
                    const box = event.currentTarget.getBoundingClientRect();
                    show(point, box.left + box.width / 2, box.top + box.height / 2);
                  }}
                  onBlur={() => setHover(null)}
                />
              </g>
            );
          })}
        </g>
        {points.length === 0 && <text x="180" y="94" textAnchor="middle" fill="#d7e0e8" fontSize="7">No geographic points in this time range</text>}
      </svg>
      {hover !== null && (
        <div
          style={{
            position: "absolute",
            left: hover.x,
            top: hover.y,
            transform: `translate(${hover.flipX ? "calc(-100% - 12px)" : "12px"}, ${hover.flipY ? "calc(-100% - 12px)" : "12px"})`,
            pointerEvents: "none",
            zIndex: 1,
            maxWidth: 260,
            padding: "6px 8px",
            borderRadius: 4,
            background: "#16222ef2",
            border: "1px solid #3a4b5c",
            color: "#d7e0e8",
            font: "11px/1.45 system-ui, sans-serif",
            boxShadow: "0 2px 8px #00000099",
          }}
        >
          <div style={{ fontWeight: 600, marginBottom: hover.point.details.length === 0 ? 0 : 3 }}>
            {pointLabel(hover.point)}
          </div>
          {hover.point.details.map((detail) => (
            <div key={detail.name} style={{ display: "flex", gap: 12, justifyContent: "space-between", whiteSpace: "nowrap" }}>
              <span style={{ opacity: 0.7 }}>{detail.name}</span>
              <span>{detail.text}</span>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
