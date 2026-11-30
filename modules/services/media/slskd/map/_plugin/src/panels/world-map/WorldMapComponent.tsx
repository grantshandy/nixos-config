import L from "leaflet";
import "leaflet/dist/leaflet.css";
import { ReactElement, useCallback, useEffect, useMemo, useRef, useState } from "react";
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

// CARTO's "dark matter" basemap: OpenStreetMap data, served without an API
// key, and dark enough to sit in a Perses dashboard without fighting it.
const DEFAULT_TILE_URL = "https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png";
const DEFAULT_TILE_SUBDOMAINS = "abcd";
const DEFAULT_TILE_ATTRIBUTION =
  '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors, ' +
  '&copy; <a href="https://carto.com/attributions">CARTO</a>';
const DEFAULT_MAX_ZOOM = 19;
const BACKGROUND = "#101923";

// Leaflet ships a light theme and its own container background, so the parts
// of it that show through are restated here. Scoped to the panel's own class
// rather than left global, since Perses renders every panel into one document.
const STYLES = `
.perses-world-map .leaflet-container { background: ${BACKGROUND}; font: inherit; outline: none; }
.perses-world-map .leaflet-control-attribution {
  background: #16222ecc; color: #8aa0b5; font-size: 9px; padding: 0 4px;
}
.perses-world-map .leaflet-control-attribution a { color: #a8bccf; }
.perses-world-map .leaflet-bar { border: 1px solid #3a4b5c; }
.perses-world-map .leaflet-bar a {
  background: #16222e; color: #d7e0e8; border-bottom-color: #3a4b5c;
}
.perses-world-map .leaflet-bar a:hover { background: #1e2d3b; color: #fff; }
.perses-world-map .leaflet-interactive:focus { outline: none; }
`;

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

function pointSummary(point: WorldMapPlottedPoint): string {
  return [pointLabel(point), ...point.details.map((detail) => `${detail.name}: ${detail.text}`)]
    .join(" — ");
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

  const frame = useRef<HTMLDivElement>(null);
  const container = useRef<HTMLDivElement>(null);
  const map = useRef<L.Map | null>(null);
  const dots = useRef<L.LayerGroup | null>(null);
  const framed = useRef(false);
  const [hover, setHover] = useState<Hover | null>(null);

  // Positioned off the pointer rather than off the dot, which keeps the card
  // in the right place while the map is being panned or zoomed under it.
  const show = useCallback((point: WorldMapPlottedPoint, clientX: number, clientY: number): void => {
    const bounds = frame.current?.getBoundingClientRect();
    if (bounds === undefined) return;
    const x = clientX - bounds.left;
    const y = clientY - bounds.top;
    setHover({ point, x, y, flipX: x > bounds.width * 0.6, flipY: y > bounds.height * 0.6 });
  }, []);

  const tileUrl = spec.tileUrl ?? DEFAULT_TILE_URL;
  const tileAttribution = spec.tileAttribution ?? DEFAULT_TILE_ATTRIBUTION;
  const tileSubdomains = spec.tileSubdomains ?? DEFAULT_TILE_SUBDOMAINS;
  const maxZoom = spec.maxZoom ?? DEFAULT_MAX_ZOOM;

  // One map for the panel's lifetime: Leaflet owns the DOM inside its
  // container, so it is built outside React's rendering and only fed new dots.
  useEffect(() => {
    const element = container.current;
    if (element === null) return;

    const instance = L.map(element, {
      minZoom: 1,
      maxZoom,
      worldCopyJump: true,
      // The wheel belongs to the dashboard until the map is clicked, otherwise
      // scrolling past the panel zooms it instead of moving the page.
      scrollWheelZoom: false,
    });
    instance.setView([20, 0], 2);

    L.tileLayer(tileUrl, {
      attribution: tileAttribution,
      subdomains: tileSubdomains,
      detectRetina: true,
      maxZoom,
    }).addTo(instance);

    instance.on("click", () => instance.scrollWheelZoom.enable());
    // A native mouseleave rather than Leaflet's `mouseout`, which also fires
    // when the pointer moves from the map onto one of its own dots.
    const release = (): void => {
      instance.scrollWheelZoom.disable();
    };
    element.addEventListener("mouseleave", release);

    // Panels are resized by dragging the dashboard grid, which Leaflet cannot
    // see on its own.
    const observer = new ResizeObserver(() => instance.invalidateSize());
    observer.observe(element);

    map.current = instance;
    dots.current = L.layerGroup().addTo(instance);

    return () => {
      element.removeEventListener("mouseleave", release);
      observer.disconnect();
      instance.remove();
      map.current = null;
      dots.current = null;
      setHover(null);
    };
  }, [tileUrl, tileAttribution, tileSubdomains, maxZoom]);

  useEffect(() => {
    const instance = map.current;
    const group = dots.current;
    if (instance === null || group === null) return;
    group.clearLayers();

    for (const point of points) {
      const position: L.LatLngTuple = [point.latitude, point.longitude];
      const radius = Math.max(4, Math.min(18, point.size ?? 6));
      const color = point.color ?? DEFAULT_COLOR;
      const summary = pointSummary(point);

      group.addLayer(L.circleMarker(position, {
        radius: radius * 2.1,
        stroke: false,
        fillColor: color,
        fillOpacity: 0.16,
        interactive: false,
      }));

      const dot = L.circleMarker(position, {
        radius,
        color: "#ffffff",
        opacity: 0.85,
        weight: 1.5,
        fillColor: color,
        fillOpacity: 1,
      });
      const track = (event: L.LeafletEvent): void => {
        const { originalEvent } = event as L.LeafletMouseEvent;
        show(point, originalEvent.clientX, originalEvent.clientY);
      };
      dot.on({ mouseover: track, mousemove: track, mouseout: () => setHover(null) });
      // Reachable from the keyboard too, which the dots of an SVG-only map
      // were not. The element only exists once Leaflet has drawn the layer.
      dot.on("add", () => {
        const path = dot.getElement();
        if (!path) return;
        path.setAttribute("tabindex", "0");
        path.setAttribute("role", "img");
        path.setAttribute("aria-label", summary);
        path.addEventListener("focus", () => {
          const box = path.getBoundingClientRect();
          show(point, box.left + box.width / 2, box.top + box.height / 2);
        });
        path.addEventListener("blur", () => setHover(null));
      });
      group.addLayer(dot);
    }

    // Framed once, so a refresh that adds a location never yanks the view out
    // from under someone who has panned or zoomed it.
    if (!framed.current && points.length > 0 && spec.center === undefined && spec.zoom === undefined) {
      framed.current = true;
      instance.fitBounds(L.latLngBounds(points.map((point): L.LatLngTuple => [point.latitude, point.longitude])), {
        padding: [24, 24],
        maxZoom: 6,
      });
    }
  }, [points, show, spec.center, spec.zoom]);

  // An explicit view is applied on every change, since it is configuration
  // rather than something the panel inferred.
  useEffect(() => {
    const instance = map.current;
    if (instance === null || (spec.center === undefined && spec.zoom === undefined)) return;
    instance.setView(
      spec.center === undefined ? instance.getCenter() : [spec.center.latitude, spec.center.longitude],
      spec.zoom ?? instance.getZoom(),
    );
  }, [spec.center, spec.zoom]);

  return (
    <div
      ref={frame}
      className="perses-world-map"
      style={{ position: "relative", width: "100%", height: "100%", minHeight: 180, overflow: "hidden", borderRadius: 3 }}
    >
      <style>{STYLES}</style>
      <div ref={container} style={{ position: "absolute", inset: 0 }} />
      {points.length === 0 && (
        <div style={{ position: "absolute", inset: 0, display: "grid", placeItems: "center", pointerEvents: "none", color: "#d7e0e8", font: "12px/1.4 system-ui, sans-serif", textShadow: `0 1px 3px ${BACKGROUND}` }}>
          No geographic points in this time range
        </div>
      )}
      {hover !== null && (
        <div
          style={{
            position: "absolute",
            left: hover.x,
            top: hover.y,
            transform: `translate(${hover.flipX ? "calc(-100% - 12px)" : "12px"}, ${hover.flipY ? "calc(-100% - 12px)" : "12px"})`,
            pointerEvents: "none",
            // Above Leaflet's own controls, which reach z-index 1000.
            zIndex: 1001,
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
