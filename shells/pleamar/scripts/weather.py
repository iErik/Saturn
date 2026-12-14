#!/usr/bin/env python3
"""Lightweight weather fetcher for Saturn's Calendar & Weather widget.

Uses Open-Meteo (free, no API key required) + ipwho.is fallback when no
`location.weather_city` is configured in `~/.config/saturn/settings.json`.
Caches results in `~/.cache/saturn/weather.json` for 20 minutes.

Usage:
  python3 scripts/weather.py fetch [--force]
  python3 scripts/weather.py toggle-unit
  python3 scripts/weather.py set-city [CITY]
"""

from __future__ import annotations

import datetime
import json
import os
import sys
import time
import urllib.parse
import urllib.request
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import Any

from safe_files import atomic_write_text, locked

CACHE_TTL_SEC = 1200  # 20 minutes
HTTP_TIMEOUT = 5.0
USER_AGENT = "SaturnShell/1.0"

DOW_NAMES = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]


def settings_path() -> Path:
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".config")
    return base / "saturn" / "settings.json"


def cache_path() -> Path:
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".cache")
    return base / "saturn" / "weather.json"


def load_settings() -> dict[str, Any]:
    p = settings_path()
    if p.is_file():
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {}


def save_settings(data: dict[str, Any]) -> None:
    atomic_write_text(settings_path(), json.dumps(data, indent=2) + "\n")


@contextmanager
def location_update() -> Iterator[dict[str, Any]]:
    """Change settings.json's `location` under its lock (the same one
    settings_backend.py takes), so a change Saturn Settings makes meanwhile
    is not lost."""
    with locked(settings_path()):
        cfg = load_settings()
        loc_cfg = cfg.get("location")
        if not isinstance(loc_cfg, dict):
            loc_cfg = {}
            cfg["location"] = loc_cfg
        yield loc_cfg
        save_settings(cfg)


def http_json(url: str) -> dict[str, Any] | None:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            data = json.loads(raw)
            return data if isinstance(data, dict) else None
    except Exception:
        return None


def wmo_info(code: int, is_day: bool = True) -> tuple[str, int]:
    """Map WMO weather code to (label, icon_id).

    Icon IDs:
      0 = sun (clear day)
      1 = moon (clear night)
      2 = partly cloudy (cloud-sun)
      3 = cloudy / overcast (cloud)
      4 = rain / drizzle / showers (cloud-rain)
      5 = snow (cloud-snow)
      6 = thunderstorm (cloud-lightning)
      7 = fog (cloud-fog)
    """
    if code == 0:
        return ("Clear sky", 0 if is_day else 1)
    if code == 1:
        return ("Mainly clear", 0 if is_day else 1)
    if code == 2:
        return ("Partly cloudy", 2)
    if code == 3:
        return ("Overcast", 3)
    if code in (45, 48):
        return ("Foggy", 7)
    if code in (51, 53, 55, 56, 57):
        return ("Drizzle", 4)
    if code in (61, 63, 65, 66, 67):
        return ("Rain", 4)
    if code in (71, 73, 75, 77, 85, 86):
        return ("Snow", 5)
    if code in (80, 81, 82):
        return ("Showers", 4)
    if code in (95, 96, 99):
        return ("Thunderstorm", 6)
    return ("Cloudy", 3)


def format_place(city: str, region: str = "", country: str = "") -> str:
    city = city.strip()
    region = region.strip()
    country = country.strip()
    if not city:
        return region or country or "Local"
    # Prefer a short state/region code (e.g. "SP", "CA") or distinct region name;
    # avoid duplicating when city and region share the same name (e.g. Sao Paulo).
    if region and region.casefold() != city.casefold():
        return f"{city}, {region}"
    if country and country.casefold() != city.casefold():
        return f"{city}, {country}"
    return city


def resolve_location(explicit_city: str) -> tuple[float, float, str] | None:
    if explicit_city:
        q = urllib.parse.quote(explicit_city)
        geo = http_json(
            f"https://geocoding-api.open-meteo.com/v1/search?name={q}&count=1&language=en&format=json"
        )
        if geo and isinstance(geo.get("results"), list) and geo["results"]:
            top = geo["results"][0]
            lat = float(top["latitude"])
            lon = float(top["longitude"])
            name = str(top.get("name") or explicit_city)
            admin1 = str(top.get("admin1") or "")
            cc = str(top.get("country_code") or "")
            return (lat, lon, format_place(name, admin1, cc))
        return None

    # Auto-detect location by IP when no city is configured.
    ip_data = http_json("https://ipwho.is/")
    if ip_data and ip_data.get("success") is True and "latitude" in ip_data and "longitude" in ip_data:
        city = str(ip_data.get("city") or "")
        region = str(ip_data.get("region_code") or ip_data.get("region") or "")
        cc = str(ip_data.get("country_code") or "")
        return (
            float(ip_data["latitude"]),
            float(ip_data["longitude"]),
            format_place(city, region, cc),
        )

    ip_fb = http_json("http://ip-api.com/json/?fields=status,city,region,countryCode,lat,lon")
    if ip_fb and ip_fb.get("status") == "success":
        city = str(ip_fb.get("city") or "")
        region = str(ip_fb.get("region") or "")
        cc = str(ip_fb.get("countryCode") or "")
        return (
            float(ip_fb["lat"]),
            float(ip_fb["lon"]),
            format_place(city, region, cc),
        )
    return None


def read_cache() -> dict[str, Any] | None:
    p = cache_path()
    if not p.is_file():
        return None
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def write_cache(payload: dict[str, Any]) -> None:
    atomic_write_text(cache_path(), json.dumps(payload))


def fetch_weather(force: bool = False) -> dict[str, Any]:
    cfg = load_settings()
    loc_cfg = cfg.get("location") if isinstance(cfg.get("location"), dict) else {}
    city_pref = str(loc_cfg.get("weather_city") or "").strip()
    unit_pref = str(loc_cfg.get("weather_unit") or "c").strip().lower()
    if unit_pref not in ("c", "f"):
        unit_pref = "c"
    unit_sym = "F" if unit_pref == "f" else "C"

    cached = read_cache()
    now_ts = time.time()
    if (
        not force
        and cached
        and cached.get("ok") is True
        and cached.get("city_pref") == city_pref
        and cached.get("unit") == unit_sym
        and (now_ts - float(cached.get("ts") or 0)) < CACHE_TTL_SEC
    ):
        return cached

    loc = resolve_location(city_pref)
    if not loc:
        if city_pref:
            return {
                "ok": False,
                "unit": unit_sym,
                "city": city_pref,
                "error": "city_not_found",
            }
        if cached and cached.get("ok") is True:
            return cached
        return {
            "ok": False,
            "unit": unit_sym,
            "city": "Offline",
            "error": "location_failed",
        }

    lat, lon, city_name = loc
    unit_param = "&temperature_unit=fahrenheit" if unit_pref == "f" else ""
    url = (
        f"https://api.open-meteo.com/v1/forecast"
        f"?latitude={lat:.4f}&longitude={lon:.4f}"
        f"&current=temperature_2m,weather_code,is_day"
        f"&daily=weather_code,temperature_2m_max,temperature_2m_min"
        f"&timezone=auto&forecast_days=7{unit_param}"
    )
    data = http_json(url)
    if not data or not isinstance(data.get("current"), dict) or not isinstance(data.get("daily"), dict):
        if cached and cached.get("ok") is True:
            return cached
        return {
            "ok": False,
            "unit": unit_sym,
            "city": city_name,
            "error": "forecast_failed",
        }

    cur = data["current"]
    daily = data["daily"]
    cur_temp = round(float(cur.get("temperature_2m", 0)))
    cur_code = int(cur.get("weather_code", 0))
    cur_is_day = int(cur.get("is_day", 1)) == 1
    cur_label, cur_icon = wmo_info(cur_code, cur_is_day)

    times = daily.get("time") or []
    codes = daily.get("weather_code") or []
    highs = daily.get("temperature_2m_max") or []
    lows = daily.get("temperature_2m_min") or []

    days: list[dict[str, Any]] = []
    for i in range(min(7, len(times), len(codes), len(highs), len(lows))):
        try:
            dt = datetime.date.fromisoformat(str(times[i]))
            dow = DOW_NAMES[dt.weekday()]
        except Exception:
            dow = "—"
        _, d_icon = wmo_info(int(codes[i]), True)
        days.append({
            "dow": dow,
            "icon": d_icon,
            "hi": f"{round(float(highs[i]))}°",
            "lo": f"{round(float(lows[i]))}°",
        })

    result = {
        "ok": True,
        "ts": now_ts,
        "city_pref": city_pref,
        "city": city_name,
        "unit": unit_sym,
        "temp": f"{cur_temp}°{unit_sym}",
        "condition": cur_label,
        "icon": cur_icon,
        "days": days,
    }
    write_cache(result)
    return result


def toggle_unit() -> dict[str, Any]:
    with location_update() as loc_cfg:
        cur = str(loc_cfg.get("weather_unit") or "c").strip().lower()
        loc_cfg["weather_unit"] = "f" if cur == "c" else "c"
    return fetch_weather(force=True)


def set_city(city: str) -> dict[str, Any]:
    city = city.strip()
    with location_update() as loc_cfg:
        prev_city = str(loc_cfg.get("weather_city") or "")
        loc_cfg["weather_city"] = city
    res = fetch_weather(force=True)
    # If an explicit city could not be geocoded, restore the previous preference
    # so future auto-refreshes aren't stuck on a typo, unless it changed meanwhile.
    if not res.get("ok") and city:
        with location_update() as loc_cfg:
            if loc_cfg.get("weather_city") == city:
                loc_cfg["weather_city"] = prev_city
    return res


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) >= 2 else "fetch"
    if cmd == "toggle-unit":
        print(json.dumps(toggle_unit()))
    elif cmd == "set-city":
        city = " ".join(sys.argv[2:]).strip()
        print(json.dumps(set_city(city)))
    else:
        force = "--force" in sys.argv[2:]
        print(json.dumps(fetch_weather(force=force)))


if __name__ == "__main__":
    main()
