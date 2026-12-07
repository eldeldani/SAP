# Prechecks SAP en Azure (SLES 15)

Comprobaciones de solo lectura que se lanzan **antes** de instalar SAP HANA o un servidor de aplicación S/4HANA / NetWeaver sobre una VM de Azure con SLES 15. No modifican nada: solo informan.

| Script | Qué revisa | Dónde se ejecuta |
|---|---|---|
| `sap_preflight_sles.sh` | Sistema operativo: versión/SP, registro, hostname, NTP, saptune, paquetes y problemas conocidos, ajustes HANA, file systems | En la VM, como root |
| `sap_preflight_azure.sh` | Azure: tamaño de VM soportado, Accelerated Networking, Azure Extension for SAP, discos (tipo, caché, Write Accelerator), reloj PTP | En la VM (usa IMDS, no necesita login). Con `--with-az` confirma además contra ARM |
| `azure_sap_supported_vm_types.txt` | Lista de VMs soportadas para SAP extraída de la nota 1928533 v204 | Datos |
| `azure_hana_certified_vm_types.txt` | Lista de VMs certificadas para HANA (vacía, la mantienes tú desde el SAP HANA Hardware Directory) | Datos |

## Uso

```bash
# Servidor HANA
./sap_preflight_sles.sh  --profile hana --json /tmp/$(hostname)_os.json
./sap_preflight_azure.sh --profile hana --json /tmp/$(hostname)_azure.json

# Servidor de aplicación (ASCS / PAS / AAS)
./sap_preflight_sles.sh  --profile app
./sap_preflight_azure.sh --profile app --with-az
```

Opciones útiles:

- `--saptune-solution <nombre>` en el script de SO, si usas otra solución distinta de `HANA` / `S4HANA-APPSERVER` (p. ej. `NETWEAVER`, `S4HANA-APP+DB`).
- `--with-az` en el script de Azure. Requiere az CLI con sesión iniciada, por ejemplo `az login --identity` con la managed identity de la VM y permiso de lectura sobre el resource group.
- `NO_COLOR=1` para quitar los colores, por ejemplo cuando la salida va a un fichero de log.

Códigos de salida: `0` todo PASS, `1` hay algún WARN, `2` hay algún FAIL, `3` error de uso. Con estos códigos se puede usar como gate en Ansible o en un pipeline.

Cada línea indica el ID de la comprobación y la nota o fuente en la que se basa:

```
FAIL  [OS-031] insserv-compat missing (HANA / hostagent installation fails without it) (note 2578899)
WARN  [AZ-041] Only the OLD Enhanced Monitoring extension is installed: ... (note 2191498)
```

## Notas SAP en las que se basa

| Nota | Versión revisada | Uso |
|---|---|---|
| 2578899 SLES 15 Installation Note | v56 (22.01.2026) | Requisitos generales y problemas conocidos (uuidd, insserv-compat, glibc, psmisc, sssd, XFS barrier, hostname, NTP...) |
| 2684254 HANA recommended OS settings SLES 15 | export 07.12.2026 (la versión no aparece en el PDF) | NUMA, THP, KSM, governor, TSX, kernels mínimos |
| 2235581 HANA supported OS | export 07.12.2026 (la versión no aparece en el PDF) | SP de SLES 15 soportados por SPS de HANA |
| 1928533 SAP on Azure: supported products and VM types | v204 (03.12.2026) | SO soportados en Azure y lista de VMs |
| 2191498 Azure Enhanced Monitoring (Linux) | v5 (21.03.2022) | Azure Extension for SAP, Host Agent ≥ 7.21 PL47 |

Las comprobaciones que citan notas **no revisadas** (611361, 1597355, 3139184, 1275776, 2015553, 3123142) o documentación de Microsoft solo están para avisar. Conviene validarlas contra esas notas.

> Los PDF exportados de las notas 2684254, 2235581 y 1928533 tienen cortado el margen derecho. Por eso, en algunos puntos (revisiones mínimas de HANA por SP, último SP de SLES 15 "plain" soportado en Azure) el script avisa y remite a la nota en lugar de comprobar un valor exacto.

## Mantenimiento

Cuando SAP publique una versión nueva de una nota:

1. Revisar los cambios y ajustar la comprobación correspondiente (buscar el número de nota en el script).
2. Actualizar la versión en la cabecera del script y en la tabla de arriba.
3. Para la 1928533, regenerar `azure_sap_supported_vm_types.txt` y cambiar la línea de versión.
