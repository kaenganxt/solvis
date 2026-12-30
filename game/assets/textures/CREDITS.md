# Texture credits

Planet/moon/sun textures in this directory are from the **Solar System Scope
texture set** — <https://www.solarsystemscope.com/textures/> — downloaded on
2026-12-29 at the 2k (2048×1024) resolution.

## License

The Solar System Scope texture set is released under the
**Creative Commons Attribution 4.0 International (CC BY 4.0)** license
(<https://creativecommons.org/licenses/by/4.0/>). The underlying imagery is
based on NASA public-domain space images, modified by Solar System Scope.

CC BY 4.0 requires attribution: keep this file (source + license + link)
alongside the textures in any redistribution of this project.

## Files

| File | Source slug | Used for |
|------|-------------|----------|
| `sun.jpg` | `2k_sun.jpg` | Sun |
| `mercury.jpg` | `2k_mercury.jpg` | Mercury |
| `venus.jpg` | `2k_venus_atmosphere.jpg` | Venus (atmosphere/cloud view — reads as the planet seen from space) |
| `earth.jpg` | `2k_earth_daymap.jpg` | Earth |
| `moon.jpg` | `2k_moon.jpg` | Moon |
| `mars.jpg` | `2k_mars.jpg` | Mars |
| `jupiter.jpg` | `2k_jupiter.jpg` | Jupiter |
| `saturn.jpg` | `2k_saturn.jpg` | Saturn |
| `uranus.jpg` | `2k_uranus.jpg` | Uranus |
| `neptune.jpg` | `2k_neptune.jpg` | Neptune |

File names match the backend's `texture_key` (the body name lowercased), so
`solar_system.gd` looks textures up as `res://assets/textures/<texture_key>.jpg`.

## Bodies without a texture

The Solar System Scope set has **no Pluto texture** (its dwarf-planet maps —
Ceres, Eris, Haumea, Makemake — exist only as "fictional" variants on the
source site), and spacecraft (Voyager 1) have none either. Those bodies keep
their procedural palette colour — the D3 fallback — instead of shipping an
invented map.