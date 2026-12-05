package model

#point: {
	latitude:   number & >=-90 & <=90
	longitude:  number & >=-180 & <=180
	label?:     string
	color?:     =~"^#[0-9a-fA-F]{6}$"
	size?:      number & >0
}

#querySettings: {
	queryIndex: int & >=0
	name?:      string
	unit?:      "bytes" | "bytes/sec" | "decimal" | "timestamp"
	decimals?:  int & >=0
}

kind: "WorldMap"
spec: close({
	points?:          [...#point]
	latitudeLabel?:   string
	longitudeLabel?:  string
	labelLabel?:      string
	valueMode?:       "timestamp" | "size" | "ignore"
	groupLabel?:      string
	querySettings?:   [...#querySettings]
	tileUrl?:         string
	tileAttribution?: string
	tileSubdomains?:  string
	maxZoom?:         int & >0 & <=22
	center?:          {latitude: number & >=-90 & <=90, longitude: number & >=-180 & <=180}
	zoom?:            number & >0 & <=22
})
