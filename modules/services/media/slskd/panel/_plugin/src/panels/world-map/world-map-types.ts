import { PanelProps } from "@perses-dev/plugin-system";
import { TimeSeriesData } from "@perses-dev/spec";

export type QueryData = TimeSeriesData;
export type WorldMapProps = PanelProps<WorldMapOptions, QueryData>;
export type WorldMapSeries = NonNullable<TimeSeriesData["series"]>[number];

export interface WorldMapPoint {
  latitude: number;
  longitude: number;
  label?: string;
  color?: string;
  // Dot radius in pixels, now that the map is tiled rather than a fixed-scale
  // drawing of the world.
  size?: number;
}

// One row of a point's hover card, already formatted for display.
export interface WorldMapDetail {
  name: string;
  text: string;
}

export type WorldMapPlottedPoint = WorldMapPoint & { details: WorldMapDetail[] };

// Per-query presentation, keyed by position in the panel's `queries`, the same
// way Perses' own `querySettings` is. A query with a `name` contributes that
// row to the hover card of the point its series belongs to.
export interface WorldMapQuerySettings {
  queryIndex: number;
  name?: string;
  unit?: "bytes" | "bytes/sec" | "decimal" | "timestamp";
  decimals?: number;
}

export interface WorldMapCenter {
  latitude: number;
  longitude: number;
}

export interface WorldMapOptions {
  points?: WorldMapPoint[];
  latitudeLabel?: string;
  longitudeLabel?: string;
  labelLabel?: string;
  valueMode?: "timestamp" | "size" | "ignore";
  groupLabel?: string;
  querySettings?: WorldMapQuerySettings[];
  // Tiles are fetched by the browser, so pointing these at a self-hosted tile
  // server is all it takes to stop the panel talking to a third party.
  tileUrl?: string;
  tileAttribution?: string;
  tileSubdomains?: string;
  maxZoom?: number;
  // Without a center and zoom the panel frames its own points on first load
  // and then leaves the view alone, so a refresh never undoes a pan.
  center?: WorldMapCenter;
  zoom?: number;
}
