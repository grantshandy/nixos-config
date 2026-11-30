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
  unit?: "bytes" | "decimal" | "timestamp";
  decimals?: number;
}

export interface WorldMapOptions {
  points?: WorldMapPoint[];
  latitudeLabel?: string;
  longitudeLabel?: string;
  labelLabel?: string;
  valueMode?: "timestamp" | "size" | "ignore";
  groupLabel?: string;
  querySettings?: WorldMapQuerySettings[];
}
