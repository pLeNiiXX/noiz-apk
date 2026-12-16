# Horarios oficiales → `transit.sqlite`

`build_transit_db.py` descarga los GTFS oficiales de Open Data Euskadi
(índice Moveuskadi del Gobierno Vasco) y genera la base de datos que lleva la app.
Solo usa la biblioteca estándar de Python 3.9 o posterior.

```bash
python3 tools/build_gtfs/build_transit_db.py            # desde hoy, 45 días
python3 tools/build_gtfs/build_transit_db.py --dias 60  # ventana más larga
python3 tools/build_gtfs/build_transit_db.py --sin-descarga  # reutiliza out/feeds/*.zip
```

Escribe `out/transit.sqlite`, `out/transit.sqlite.gz` y `out/manifest.json` (los
dos últimos son para el bucket de Supabase) y copia la base de datos a
`assets/db/transit.sqlite`.

## Qué hace

- **Operadores:** Metro Bilbao, Renfe Cercanías, Euskotren (y de su feed, los
  tranvías de Bilbao y Vitoria-Gasteiz), Bizkaibus, Bilbobus, Dbus, Lurraldebus
  (sus 7 concesiones), TUVISA, Álavabus, el funicular de Artxanda y La Unión.
- **Nada inventado:** si un feed no se descarga o no tiene servicio en la
  ventana, el script se para.
- **Ventana de servicio:** solo los días entre `--desde` y `--desde + --dias`. Los
  calendarios se guardan como fechas sueltas en `calendar_dates`. **Hay que
  regenerar la base de datos antes de que termine la ventana** (está en
  `manifest.json → service_window`).
- **Renfe:** su feed es estatal; solo entran las paradas de Euskadi.
- **Estaciones:** los andenes se agrupan en su estación.
- **Metro Bilbao:** el feed trae una sola línea; L1 y L2 se distinguen por el
  destino de cada viaje.
- **Tamaño:** cada recorrido (paradas y minutos desde la salida) se guarda una
  vez, y cada viaje solo guarda su hora de salida. La vista `stop_times` rehace
  las horas de paso, así que la app consulta lo mismo de siempre. Unos 20 MB
  (5 MB comprimido) frente a más de 200 MB con una fila por hora de paso.

Los identificadores llevan el prefijo del operador (`m:7` es Abando de Metro,
`b:651` es la línea A0651 de Bizkaibus); los avisos en tiempo real
(`lib/data/live/official_alerts_service.dart`) usan los mismos prefijos.

Licencias y atribución: `docs/licencias-datos.md`.
