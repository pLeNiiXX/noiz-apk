#!/usr/bin/env python3
"""
Noiz — compilador de horarios oficiales (GTFS estático)
=======================================================
Descarga los GTFS oficiales de los operadores de la app desde Open Data Euskadi
(índice Moveuskadi del Gobierno Vasco) y los convierte en `transit.sqlite` con el
esquema que usa la app (operators, routes, stops, trips, stop_times, calendar,
calendar_dates). Nada se inventa: paradas, líneas, viajes y horas son los del
operador. Si un feed no se puede descargar, el script falla (no rellena huecos).

Para que la base de datos quepa en la app se guarda una ventana de servicio
(por defecto, desde hoy y los 45 días siguientes): hay que volver a ejecutarlo
cada pocas semanas. Las estaciones con andenes se agrupan en una sola parada
(la estación), y de Renfe Cercanías (feed estatal) solo entra lo que pasa por
Euskadi.

    python3 tools/build_gtfs/build_transit_db.py [--dias 45] [--desde AAAAMMDD] [--sin-descarga]

Salida: tools/build_gtfs/out/{transit.sqlite, transit.sqlite.gz, manifest.json}
y una copia en assets/db/transit.sqlite.
Licencias: docs/licencias-datos.md (CC BY 4.0; atribución obligatoria).
"""

import argparse
import csv
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import sqlite3
import sys
import time
import urllib.request
import zipfile
from collections import defaultdict
from datetime import date, datetime, timedelta, timezone

BASE = "https://opendata.euskadi.eus/transport/moveuskadi"
INDICE = f"{BASE}/data-index-gtfs.json"

# operator_id, nombre, territorio, modo, color, tiene tiempo real (feed GTFS-RT oficial)
OPERATORS_DATA = [
    ("metro", "Metro Bilbao", "bizkaia", "metro", "#E8590C", 1),
    ("renfe", "Renfe Cercanías", "bizkaia", "train", "#D0142B", 1),
    ("euskotren", "Euskotren", "bizkaia", "train", "#025DA9", 1),
    ("tranbia_bilbao", "Tranvía de Bilbao", "bizkaia", "tram", "#2FA650", 1),
    ("tranbia_gasteiz", "Tranvía de Vitoria-Gasteiz", "araba", "tram", "#2FA650", 1),
    ("bizkaibus", "Bizkaibus", "bizkaia", "bus", "#2E9E4F", 1),
    ("bilbobus", "Bilbobus", "bizkaia", "bus", "#D7143C", 0),
    ("dbus", "Dbus", "gipuzkoa", "bus", "#1D7FD1", 0),
    ("lurraldebus", "Lurraldebus", "gipuzkoa", "bus", "#5E9424", 0),
    ("tuvisa", "TUVISA", "araba", "bus", "#12979F", 0),
    ("alavabus", "Álavabus", "araba", "bus", "#B04A8E", 0),
    ("artxanda", "Funicular de Artxanda", "bizkaia", "funicular", "#DC0B0B", 0),
    ("la_union", "La Unión", "araba", "bus", "#30609D", 0),
]
OPERADOR = {o[0]: o for o in OPERATORS_DATA}

# feed (ruta en Moveuskadi) -> operador de la app. Euskotren trae también los tranvías (por agencia).
FEEDS = [
    ("metro_bilbao/gtfs_metro_bilbao", "metro"),
    ("renfe_cercanias/gtfs_renfe_cercanias", "renfe"),
    ("euskotren/gtfs_euskotren", "euskotren"),
    ("bizkaibus/gtfs_bizkaibus", "bizkaibus"),
    ("bilbobus/gtfs_bilbobus", "bilbobus"),
    ("dbus/gtfs_dbus", "dbus"),
    ("tuvisa/gtfs_tuvisa", "tuvisa"),
    ("alavabus/gtfs_alavabus", "alavabus"),
    ("funicular_artxanda/gtfs_funicular_artxanda", "artxanda"),
    ("la_union/gtfs_la_union", "la_union"),
    ("lurraldebus/pesa/gtfs_pesa", "lurraldebus"),
    ("lurraldebus/ekialdebus/gtfs_ekialdebus", "lurraldebus"),
    ("lurraldebus/guipuzkoana/gtfs_guipuzkoana", "lurraldebus"),
    ("lurraldebus/goierrialdea/gtfs_goierrialdea", "lurraldebus"),
    ("lurraldebus/tbh/gtfs_tbh", "lurraldebus"),
    ("lurraldebus/tolosaldea/gtfs_tolosaldea", "lurraldebus"),
    ("lurraldebus/euskotren_bus/gtfs_euskotren_bus", "lurraldebus"),
]

# Agencias del feed de Euskotren que en la app son otro operador
AGENCIA_OPERADOR = {"EUS_TrBi": "tranbia_bilbao", "EUS_TrGa": "tranbia_gasteiz"}

# Metro Bilbao publica una sola línea; L1 y L2 se distinguen por el destino del viaje
METRO_L2 = {"kabiezes", "basauri", "santurtzi", "portugalete", "sestao", "urbinaga", "barakaldo",
            "ansio", "bagatza", "peñota", "abatxolo", "gurutzeta", "cruces", "ariz", "etxebarri-basauri"}

# Euskadi (para recortar el feed estatal de Renfe)
LAT_MIN, LAT_MAX, LON_MIN, LON_MAX = 42.45, 43.47, -3.47, -1.70

# prefijo de los identificadores de parada (cortos: se repiten en cada hora de paso)
PREFIJO = {"metro": "m", "renfe": "r", "euskotren": "e", "tranbia_bilbao": "tb", "tranbia_gasteiz": "tg",
           "bizkaibus": "b", "bilbobus": "bb", "dbus": "d", "tuvisa": "tu", "alavabus": "a", "artxanda": "f",
           "la_union": "u"}

DIAS = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")


def log(msg):
    print(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}", flush=True)


# ------------------------------------------------------------------ descarga y lectura

def descarga(ruta, carpeta, sin_descarga):
    nombre = os.path.join(carpeta, os.path.basename(ruta) + ".zip")
    if sin_descarga and os.path.exists(nombre):
        return nombre
    url = f"{BASE}/{ruta}.zip"
    req = urllib.request.Request(url, headers={"User-Agent": "noiz-build-gtfs/1.0"})
    with urllib.request.urlopen(req, timeout=180) as r, open(nombre + ".part", "wb") as f:
        shutil.copyfileobj(r, f)
    os.replace(nombre + ".part", nombre)
    return nombre


def tabla(zf, nombre):
    m = [n for n in zf.namelist() if n.split("/")[-1] == nombre]
    if not m:
        return []
    with zf.open(m[0]) as f:
        lector = csv.DictReader(io.TextIOWrapper(f, encoding="utf-8-sig", newline=""))
        return [{(k or "").strip(): (v or "").strip() for k, v in fila.items()} for fila in lector]


def segundos(t):
    """'7:05:00' -> 25500. Las horas de más de 24 (servicio de madrugada) se mantienen."""
    if not t:
        return None
    h, m, s = (t.split(":") + ["0", "0"])[:3]
    return int(h) * 3600 + int(m) * 60 + int(s)


def fecha(d):
    return datetime.strptime(d, "%Y%m%d").date()


def base36(n):
    c = "0123456789abcdefghijklmnopqrstuvwxyz"
    s = ""
    while True:
        n, r = divmod(n, 36)
        s = c[r] + s
        if not n:
            return s


def corto(prefijo, orig):
    """Identificador estable y corto: el original del operador, sin prefijos NeTEx repetidos."""
    orig = re.sub(r"^ES:Euskotren:(StopPlace|Quay|Place|Line|Service):", "", orig).rstrip(":")
    return f"{prefijo}:{orig}"


def territorio(op, lat, lon):
    if op in ("euskotren", "renfe", "la_union", "lurraldebus"):
        if lat < 42.96:
            return "araba"
        if lon > -2.42:
            return "gipuzkoa"
        return "bizkaia"
    return OPERADOR[op][2]


def limpia_destino(texto):
    t = (texto or "").strip()
    m = re.search(r"\(([^)]+)\)\s*$", t)          # Bilbobus: "PT-Semana / (OTXARKOAGA)"
    if m:
        t = m.group(1)
    return t.strip(" /-")


# ------------------------------------------------------------------ calendario

def servicios_activos(calendar, calendar_dates, desde, hasta):
    """service_id -> fechas activas dentro de [desde, hasta]."""
    activos = defaultdict(set)
    for c in calendar:
        try:
            ini, fin = max(fecha(c["start_date"]), desde), min(fecha(c["end_date"]), hasta)
        except (KeyError, ValueError):
            continue
        d = ini
        while d <= fin:
            if c.get(DIAS[d.weekday()]) == "1":
                activos[c["service_id"]].add(d)
            d += timedelta(days=1)
    for cd in calendar_dates:
        try:
            d = fecha(cd["date"])
        except (KeyError, ValueError):
            continue
        if not desde <= d <= hasta:
            continue
        if cd.get("exception_type") == "1":
            activos[cd["service_id"]].add(d)
        elif cd.get("exception_type") == "2":
            activos[cd["service_id"]].discard(d)
    return {s: ds for s, ds in activos.items() if ds}


# ------------------------------------------------------------------ un feed

class Compilador:
    def __init__(self, desde, hasta):
        self.desde, self.hasta = desde, hasta
        self.routes, self.stops, self.trips = {}, {}, []
        self.patrones = {}              # recorrido (paradas y desfases) -> id
        self.n_horas = 0
        self.calendar_dates = []
        self.n_trip = 0
        self.n_serv = defaultdict(int)
        self.fuentes = []

    def feed(self, ruta_zip, op_feed, url, prefijo_feed):
        zf = zipfile.ZipFile(ruta_zip)
        agencias = {a.get("agency_id", ""): a.get("agency_name", "") for a in tabla(zf, "agency.txt")}
        activos = servicios_activos(tabla(zf, "calendar.txt"), tabla(zf, "calendar_dates.txt"), self.desde, self.hasta)
        if not activos:
            raise SystemExit(f"{os.path.basename(ruta_zip)}: ningún servicio entre {self.desde} y {self.hasta}")
        # service_id corto y único en toda la base de datos; se guarda como fechas sueltas (calendar_dates)
        servicio = {}
        for s in sorted(activos):
            self.n_serv[op_feed] += 1
            servicio[s] = f"{op_feed[:3]}{base36(self.n_serv[op_feed])}"
            self.calendar_dates += [(servicio[s], d.strftime("%Y%m%d"), 1) for d in sorted(activos[s])]

        # paradas: los andenes se agrupan en su estación
        crudas = {s["stop_id"]: s for s in tabla(zf, "stops.txt")}
        def canonica(sid):
            s = crudas.get(sid)
            p = s.get("parent_station", "") if s else ""
            return p if p and p in crudas else sid

        rutas = {r["route_id"]: r for r in tabla(zf, "routes.txt")}
        def op_de(route):
            ag = route.get("agency_id", "")
            clave = re.sub(r"^ES:Euskotren:Operator:|:$", "", ag)
            return AGENCIA_OPERADOR.get(clave, op_feed)

        viajes = {}
        for t in tabla(zf, "trips.txt"):
            if t.get("service_id") in servicio and t.get("route_id") in rutas:
                viajes[t["trip_id"]] = t

        horas = defaultdict(list)
        for st in tabla(zf, "stop_times.txt"):
            if st.get("trip_id") in viajes:
                horas[st["trip_id"]].append(st)

        n_viajes = 0
        for tid, t in viajes.items():
            filas = sorted(horas.get(tid, []), key=lambda x: int(x["stop_sequence"] or 0))
            route = rutas[t["route_id"]]
            op = op_de(route)
            prefijo = PREFIJO.get(op, prefijo_feed)
            paradas = []
            for st in filas:
                sid = canonica(st["stop_id"])
                s = crudas.get(sid)
                if not s or not s.get("stop_lat") or not s.get("stop_lon"):
                    continue
                lat, lon = float(s["stop_lat"]), float(s["stop_lon"])
                if op == "renfe" and not (LAT_MIN <= lat <= LAT_MAX and LON_MIN <= lon <= LON_MAX):
                    continue
                llegada, salida = segundos(st.get("arrival_time")), segundos(st.get("departure_time"))
                if llegada is None and salida is None:
                    continue
                if paradas and paradas[-1][0] == sid:      # dos andenes seguidos de la misma estación
                    continue
                paradas.append((sid, llegada if llegada is not None else salida,
                                salida if salida is not None else llegada, lat, lon))
            if len(paradas) < 2:
                continue

            ultimo = crudas[paradas[-1][0]]["stop_name"]
            destino = limpia_destino(t.get("trip_headsign")) or ultimo
            linea = route.get("route_short_name") or ""
            if op == "metro":
                linea = "L2" if destino.lower() in METRO_L2 else "L1"
            elif op == "artxanda":
                linea = linea or "FUN"
            linea = linea or route.get("route_long_name", "")[:12]
            rid = corto(prefijo, f"{route['route_id']}:{linea}" if op == "metro" else route["route_id"])
            if rid not in self.routes:
                color = route.get("route_color", "")
                largo = re.sub(r"\s+", " ", route.get("route_long_name", "")).strip()
                if op == "metro":
                    largo = "Plentzia - Etxebarri" if linea == "L1" else "Kabiezes - Basauri"
                self.routes[rid] = (rid, op, linea, largo or linea, int(route.get("route_type") or 3),
                                    f"#{color.upper()}" if re.fullmatch(r"[0-9A-Fa-f]{6}", color) else OPERADOR[op][4],
                                    OPERADOR[op][2])

            # cada recorrido (paradas + minutos desde la salida) se guarda una vez; el viaje, su hora de salida
            inicio = paradas[0][2]
            clave = []
            for sid, llegada, salida, lat, lon in paradas:
                pid = corto(prefijo, sid)
                if pid not in self.stops:
                    s = crudas[sid]
                    self.stops[pid] = (pid, op, s["stop_name"], round(lat, 6), round(lon, 6), s.get("zone_id") or None,
                                       None, territorio(op, lat, lon))
                clave.append((pid, llegada - inicio, salida - inicio))
            patron = self.patrones.setdefault(tuple(clave), len(self.patrones) + 1)
            self.n_horas += len(clave)
            self.n_trip += 1
            direccion = t.get("direction_id")
            self.trips.append((base36(self.n_trip), rid, servicio[t["service_id"]], destino,
                               int(direccion) if direccion in ("0", "1") else None, linea, patron, inicio))
            n_viajes += 1

        nombre = ", ".join(sorted({v for v in agencias.values() if v})) or op_feed
        self.fuentes.append({"operador": op_feed, "agencias": nombre, "url": url, "viajes": n_viajes})
        log(f"  {os.path.basename(ruta_zip):34s} {n_viajes:6d} viajes  ({nombre})")


# ------------------------------------------------------------------ base de datos

ESQUEMA = """
CREATE TABLE operators (
    operator_id TEXT PRIMARY KEY, name TEXT NOT NULL, territory TEXT NOT NULL DEFAULT 'bizkaia',
    mode TEXT NOT NULL DEFAULT 'metro', color_hex TEXT NOT NULL DEFAULT '#E8590C', has_realtime INTEGER NOT NULL DEFAULT 1);
CREATE TABLE routes (
    route_id TEXT PRIMARY KEY, operator_id TEXT NOT NULL, route_short_name TEXT NOT NULL, route_long_name TEXT NOT NULL,
    route_type INTEGER NOT NULL, route_color TEXT, territory TEXT NOT NULL DEFAULT 'bizkaia');
CREATE TABLE stops (
    stop_id TEXT PRIMARY KEY, operator_id TEXT NOT NULL, stop_name TEXT NOT NULL, stop_lat REAL NOT NULL,
    stop_lon REAL NOT NULL, zone_id TEXT, parent_station TEXT, territory TEXT NOT NULL DEFAULT 'bizkaia');
CREATE TABLE trips (
    trip_id TEXT PRIMARY KEY, route_id TEXT NOT NULL, service_id TEXT NOT NULL, trip_headsign TEXT,
    direction_id INTEGER, inferred_line TEXT,
    pattern_id INTEGER NOT NULL, start_s INTEGER NOT NULL) WITHOUT ROWID;
-- Cada recorrido distinto (paradas en orden y segundos desde la salida del viaje) se guarda una sola vez
CREATE TABLE pattern_stops (
    pattern_id INTEGER NOT NULL, stop_sequence INTEGER NOT NULL, stop_id TEXT NOT NULL,
    arr_off INTEGER NOT NULL, dep_off INTEGER NOT NULL,
    PRIMARY KEY (pattern_id, stop_sequence)) WITHOUT ROWID;
-- La app lee stop_times como siempre: la vista reconstruye cada hora de paso (salida del viaje + desfase)
CREATE VIEW stop_times AS
    SELECT t.trip_id, ps.stop_id, ps.stop_sequence,
           printf('%02d:%02d:%02d', (t.start_s + ps.arr_off) / 3600, (t.start_s + ps.arr_off) / 60 % 60,
                  (t.start_s + ps.arr_off) % 60) AS arrival_time,
           printf('%02d:%02d:%02d', (t.start_s + ps.dep_off) / 3600, (t.start_s + ps.dep_off) / 60 % 60,
                  (t.start_s + ps.dep_off) % 60) AS departure_time
    FROM trips t JOIN pattern_stops ps ON ps.pattern_id = t.pattern_id;
CREATE TABLE calendar (
    service_id TEXT PRIMARY KEY, monday INTEGER NOT NULL, tuesday INTEGER NOT NULL, wednesday INTEGER NOT NULL,
    thursday INTEGER NOT NULL, friday INTEGER NOT NULL, saturday INTEGER NOT NULL, sunday INTEGER NOT NULL,
    start_date TEXT NOT NULL, end_date TEXT NOT NULL);
CREATE TABLE calendar_dates (
    service_id TEXT NOT NULL, date TEXT NOT NULL, exception_type INTEGER NOT NULL,
    PRIMARY KEY (service_id, date)) WITHOUT ROWID;
"""


def escribe(c, db_path):
    if os.path.exists(db_path):
        os.remove(db_path)
    conn = sqlite3.connect(db_path)
    conn.executescript("PRAGMA journal_mode=OFF; PRAGMA synchronous=0; PRAGMA page_size=4096;" + ESQUEMA)
    usados = {r[1] for r in c.routes.values()}
    conn.executemany("INSERT INTO operators VALUES (?,?,?,?,?,?)", [o for o in OPERATORS_DATA if o[0] in usados])
    conn.executemany("INSERT INTO routes VALUES (?,?,?,?,?,?,?)", c.routes.values())
    conn.executemany("INSERT INTO stops VALUES (?,?,?,?,?,?,?,?)", c.stops.values())
    conn.executemany("INSERT INTO trips VALUES (?,?,?,?,?,?,?,?)", c.trips)
    conn.executemany("INSERT INTO pattern_stops VALUES (?,?,?,?,?)",
                     ((pid, i, sid, a, d) for clave, pid in c.patrones.items() for i, (sid, a, d) in enumerate(clave, 1)))
    conn.executemany("INSERT INTO calendar_dates VALUES (?,?,?)", c.calendar_dates)
    conn.executescript("""
        CREATE INDEX idx_stops_operator ON stops (operator_id);
        CREATE INDEX idx_stops_parent ON stops (parent_station);
        CREATE INDEX idx_stops_lat ON stops (stop_lat);
        CREATE INDEX idx_routes_operator ON routes (operator_id);
        CREATE INDEX idx_trips_route ON trips (route_id);
        CREATE INDEX idx_trips_service ON trips (service_id);
        CREATE INDEX idx_trips_pattern ON trips (pattern_id, start_s);
        CREATE INDEX idx_pattern_stops_stop ON pattern_stops (stop_id);
        CREATE INDEX idx_calendar_dates_date ON calendar_dates (date);
    """)
    conn.commit()
    conn.execute("VACUUM")
    conn.close()


def sha256(ruta):
    h = hashlib.sha256()
    with open(ruta, "rb") as f:
        for bloque in iter(lambda: f.read(1 << 16), b""):
            h.update(bloque)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    ap.add_argument("--dias", type=int, default=45, help="días de servicio que se guardan (por defecto 45)")
    ap.add_argument("--desde", help="primer día (AAAAMMDD); por defecto hoy")
    ap.add_argument("--sin-descarga", action="store_true", help="usar los zip ya descargados en out/feeds")
    a = ap.parse_args()

    raiz = os.path.dirname(os.path.abspath(__file__))
    out = os.path.join(raiz, "out")
    feeds = os.path.join(out, "feeds")
    os.makedirs(feeds, exist_ok=True)
    desde = fecha(a.desde) if a.desde else date.today()
    hasta = desde + timedelta(days=a.dias - 1)
    t0 = time.time()

    log(f"Horarios oficiales del {desde:%d/%m/%Y} al {hasta:%d/%m/%Y}")
    c = Compilador(desde, hasta)
    for ruta, op in FEEDS:
        z = descarga(ruta, feeds, a.sin_descarga)
        prefijo = PREFIJO.get(op) or "l" + os.path.basename(ruta).replace("gtfs_", "")[:3]   # Lurraldebus: uno por feed
        c.feed(z, op, f"{BASE}/{ruta}.zip", prefijo)

    db = os.path.join(out, "transit.sqlite")
    escribe(c, db)
    gz = db + ".gz"
    with open(db, "rb") as fi, gzip.open(gz, "wb", compresslevel=9) as fo:
        shutil.copyfileobj(fi, fo)

    manifiesto = {
        "version": datetime.now(timezone.utc).strftime("%Y.%m.%d.%H%M"),
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "service_window": {"from": desde.isoformat(), "to": hasta.isoformat()},
        "uncompressed": {"filename": "transit.sqlite", "bytes": os.path.getsize(db), "sha256": sha256(db)},
        "compressed": {"filename": "transit.sqlite.gz", "bytes": os.path.getsize(gz), "sha256": sha256(gz)},
        "license": "CC BY 4.0 — Open Data Euskadi (Moveuskadi) y operadores; ver docs/licencias-datos.md",
        "sources": c.fuentes,
    }
    with open(os.path.join(out, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifiesto, f, ensure_ascii=False, indent=2)

    destino = os.path.join(raiz, "..", "..", "assets", "db", "transit.sqlite")
    os.makedirs(os.path.dirname(destino), exist_ok=True)
    shutil.copyfile(db, destino)
    log(f"{len(c.routes)} líneas · {len(c.stops)} paradas · {len(c.trips)} viajes · {len(c.patrones)} recorridos · "
        f"{c.n_horas} horas de paso")
    log(f"transit.sqlite {os.path.getsize(db) / 1e6:.1f} MB · comprimido {os.path.getsize(gz) / 1e6:.1f} MB · "
        f"{time.time() - t0:.0f} s → assets/db/transit.sqlite")


if __name__ == "__main__":
    sys.exit(main())
