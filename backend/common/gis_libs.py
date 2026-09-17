"""Locate native GDAL/GEOS libraries for GeoDjango.

On Linux/macOS the system packages are found automatically. On Windows the
recommended install is the GDAL wheel from cgohlke/geospatial-wheels, which
ships gdal.dll and geos_c.dll inside the ``osgeo`` package; Django cannot find
those on its own, so we point it at them unless the paths are set explicitly.
"""

import glob
import importlib.util
import os


def configure_gis_libraries(env_gdal: str | None, env_geos: str | None) -> tuple[str | None, str | None]:
    if env_gdal or env_geos or os.name != "nt":
        return env_gdal or None, env_geos or None

    spec = importlib.util.find_spec("osgeo")
    if spec is None or not spec.submodule_search_locations:
        return None, None

    osgeo_dir = list(spec.submodule_search_locations)[0]
    # Dependent DLLs (proj, sqlite, ...) live next to gdal.dll.
    os.add_dll_directory(osgeo_dir)
    os.environ["PATH"] = osgeo_dir + os.pathsep + os.environ.get("PATH", "")

    gdal = next(iter(sorted(glob.glob(os.path.join(osgeo_dir, "gdal*.dll")))), None)
    geos = os.path.join(osgeo_dir, "geos_c.dll")
    return gdal, geos if os.path.exists(geos) else None
