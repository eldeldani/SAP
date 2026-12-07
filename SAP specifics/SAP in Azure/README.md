# Prechecks SAP en Azure (SLES 15)

Comprobaciones de solo lectura que se lanzan **antes** de instalar SAP HANA o un servidor de aplicación S/4HANA / NetWeaver sobre una VM de Azure con SLES 15. No modifican nada: solo informan.

| Script | Qué revisa | Dónde se ejecuta |
|---|---|---|
| `sap_preflight_sles.sh` | Sistema operativo: versión/SP, registro, hostname, NTP, saptune, paquetes y problemas conocidos, ajustes HANA, file systems | En la VM, como root |
| `sap_preflight_azure.sh` | Azure: tamaño de VM soportado y sus restricciones (SP mínimo, Gen2, tamaño de disco de SO), Accelerated Networking, Azure Extension for SAP, discos (tipo, caché, Write Accelerator), reloj PTP | En la VM (usa IMDS, no necesita login). Con `--with-az` confirma además contra ARM |
| `azure_sap_supported_vm_types.txt` | VMs soportadas para SAP según la nota 1928533 v204, con las restricciones de cada serie | Datos |
| `azure_hana_certified_vm_types.txt` | VMs certificadas para HANA y cargas certificadas (OLTP/OLAP, single node/scale-out, Business One), según el SAP HANA Hardware Directory (exportado el 07.12.2026) | Datos |

## Uso

```bash
# Servidor HANA
./sap_preflight_sles.sh  --profile hana --hana-rev 79.04 --json /tmp/$(hostname)_os.json
./sap_preflight_azure.sh --profile hana --hana-workload oltp --json /tmp/$(hostname)_azure.json

# Servidor de aplicación (ASCS / PAS / AAS)
./sap_preflight_sles.sh  --profile app
./sap_preflight_azure.sh --profile app --with-az
```

Solo hace falta copiar los scripts al servidor. `sap_preflight_azure.sh` descarga las listas de VMs (`azure_sap_supported_vm_types.txt` y `azure_hana_certified_vm_types.txt`) de la rama `main` de este repositorio cada vez que se ejecuta, así que siempre usa la versión más reciente. Si no hay salida a internet, usa la copia local que encuentre junto al script y lo indica con un WARN. La primera sección de la salida dice de dónde ha leído cada lista y su versión.

Opciones útiles:

- `--hana-rev <revisión>` en el script de SO. Comprueba que la revisión de HANA que vas a instalar está soportada en el SP de SLES (nota 2235581). Sin esta opción, solo muestra las revisiones mínimas.
- `--saptune-solution <nombre>` en el script de SO, para exigir una solución concreta. Por defecto acepta cualquiera de las válidas para el perfil: `hana` → HANA, S4HANA-DBSERVER, NETWEAVER+HANA, S4HANA-APP+DB; `app` → S4HANA-APPSERVER, NETWEAVER, S4HANA-APP+DB, NETWEAVER+HANA.
- `--hana-workload oltp|oltp-scaleout|olap|olap-scaleout|b1` en el script de Azure: comprueba que la VM está certificada para esa carga (p. ej. `olap` para BW/4HANA).
- `--vm-list` / `--hana-list <fichero|URL>` en el script de Azure: lista concreta, local o descargada de una URL.
- `--offline` en el script de Azure: no descarga nada y usa solo las listas locales.
- `PREFLIGHT_LISTS_URL=<url base>`: variable de entorno para descargar las listas de un servidor interno en lugar de GitHub.
- `--with-az` en el script de Azure. Requiere az CLI con sesión iniciada, por ejemplo `az login --identity` con la managed identity de la VM y permiso de lectura sobre el resource group.
- `NO_COLOR=1` para quitar los colores, por ejemplo cuando la salida va a un fichero de log.

Códigos de salida: `0` todo PASS, `1` hay algún WARN, `2` hay algún FAIL, `3` error de uso. Con estos códigos se puede usar como gate en Ansible o en un pipeline.

Cada línea indica el ID de la comprobación y la nota o fuente en la que se basa:

```
FAIL  [OS-031] insserv-compat missing (HANA / hostagent installation fails without it) (note 2578899)
WARN  [AZ-041] Only the OLD Enhanced Monitoring extension is installed: ... (note 2191498)
```

## Ejecución en varios servidores (Ansible y Salt)

En `SALT - Ansible/` hay un playbook y un state que copian los scripts, los ejecutan y recogen los resultados.

### Ansible: `sap_preflight.yml`

Copia `sap_preflight_sles.sh`, `sap_preflight_azure.sh` y las dos listas de VMs a `scripts_dir` en el controlador (por defecto `/data/ansible-data/customer-data/scripts/sap_preflight`), o indica la ruta del repo clonado con `-e scripts_dir=...`.

```bash
ansible-playbook sap_preflight.yml -e target_hosts='TYSV058*' -e profile=hana -e hana_rev=79.04 -e hana_workload=oltp
ansible-playbook sap_preflight.yml -e target_hosts='TYSV06*'  -e profile=app -e checks=sles
```

| Variable | Por defecto | Uso |
|---|---|---|
| `profile` | `hana` | `hana` o `app` |
| `checks` | `[sles, azure]` | `sles`, `azure` o los dos (`-e checks=sles,azure`) |
| `hana_rev`, `hana_workload`, `saptune_solution` | vacío | Se pasan a los scripts |
| `with_az`, `offline` | `false` | Opciones del script de Azure |
| `fail_on_fail` | `false` | Marca como fallido el host con algún FAIL (para usarlo como gate) |
| `report_dir` | `/tmp/sap_preflight_reports` | En el controlador: JSON por host y un CSV con todos los hosts |

Los hosts quedan sin cambios: el directorio temporal `/var/tmp/sap_preflight` se borra al final.

### Salt: `sap_preflight.sls`

En el master, copia el state y los scripts a `file_roots`:

```
/srv/salt/sap_preflight.sls
/srv/salt/sap_preflight/sap_preflight_sles.sh
/srv/salt/sap_preflight/sap_preflight_azure.sh
/srv/salt/sap_preflight/azure_sap_supported_vm_types.txt     (opcional, copia de respaldo)
/srv/salt/sap_preflight/azure_hana_certified_vm_types.txt    (opcional, copia de respaldo)
```

```bash
salt 'TYSV058*' state.apply sap_preflight pillar='{"preflight": {"profile": "hana", "hana_rev": "79.04", "hana_workload": "oltp"}}'
salt -C 'I@servicenow:nttcms_platform:ASK_AWS_* and G@kernel:Linux' state.apply sap_preflight pillar='{"preflight": {"profile": "app", "checks": ["sles"]}}'
```

Parámetros en el pillar `preflight`: `profile`, `checks`, `hana_rev`, `hana_workload`, `saptune_solution`, `with_az`, `offline` y `fail_on_fail` (por defecto `true`: el state sale en rojo si algún check da FAIL; los WARN no lo hacen fallar).

La salida de cada script aparece en el resultado del state y queda en el minion, en `/var/tmp/sap_preflight/<minion>_sles.txt|json` y `<minion>_azure.txt|json`.

Para consolidar los resultados de todos los minions, ejecuta en el master `SALT - Ansible/sap_preflight_collect.sh` con el mismo target que usaste en el `state.apply`:

```bash
./sap_preflight_collect.sh 'TYSV058*'
./sap_preflight_collect.sh -C 'I@servicenow:nttcms_platform:ASK_AWS_* and G@kernel:Linux' -o /tmp/reports
```

Muestra un resumen por minion (OK / WARN / FAIL / NO DATA, con la fecha de cada informe) y deja en `/tmp/sap_preflight_reports` (o en `-o`) un CSV `sap_preflight_<fecha>.csv` con una fila por check y minion (`minion;check;id;status;note;message`), listo para filtrar en Excel. Los minions sin informes (state no aplicado o sin respuesta) salen como `NO DATA`. Código de salida 2 si hay algún FAIL o NO DATA.

## Notas SAP en las que se basa

| Nota | Versión revisada | Uso |
|---|---|---|
| 2578899 SLES 15 Installation Note | v56 (22.01.2026) | Requisitos generales y problemas conocidos (uuidd, insserv-compat, glibc, psmisc, sssd, XFS barrier, hostname, NTP...) |
| 2684254 HANA recommended OS settings SLES 15 | v30 (22.07.2026) | NUMA, THP, KSM, governor, TSX, kernels mínimos |
| 2235581 HANA supported OS | v93 (27.10.2026) | SP de SLES 15 soportados y revisión mínima por SPS de HANA |
| 1928533 SAP on Azure: supported products and VM types | v204 (03.12.2026) | SO soportados en Azure, lista de VMs y restricciones por serie |
| 2191498 Azure Enhanced Monitoring (Linux) | v5 (21.03.2022) | Azure Extension for SAP, Host Agent ≥ 7.21 PL47 |

Además se usa el SUSE TID 000022286 (THP y swap/cuelgues en sistemas multi-NUMA, SLES 15 SP5-SP7), revisado el 07.12.2026: kernels corregidos y reversión del workaround.

Las comprobaciones que citan notas **no revisadas** (611361, 1597355, 3139184, 1275776, 2015553, 3123142) o documentación de Microsoft solo están para avisar. Conviene validarlas contra esas notas.

## Mantenimiento

Cuando SAP publique una versión nueva de una nota:

1. Revisar los cambios y ajustar la comprobación correspondiente (buscar el número de nota en el script).
2. Actualizar la versión en la cabecera del script y en la tabla de arriba.
3. Para el SAP HANA Hardware Directory, exportar de nuevo el PDF de "Certified IaaS Platforms / Microsoft Azure" y regenerar `azure_hana_certified_vm_types.txt`.
4. Para la 1928533, regenerar `azure_sap_supported_vm_types.txt` y cambiar la línea de versión.
