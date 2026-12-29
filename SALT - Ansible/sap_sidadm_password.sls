{#-
  sap_sidadm_password.sls

  Changes the OS password of <sid>adm on the minion, and sets the same password for the
  database OS users of that SID when they exist: sqd<sid> and sdb (MaxDB), ora<sid> and
  oracle (Oracle). Only SIDs of the SAP instances detected on the minion
  (/usr/sap/sapservices, same detection as sap_instances.sh) are accepted, and only local
  users (/etc/passwd) are changed, so LDAP/AD users are never touched.

  Users changed for each selected SID (the ones that exist locally):
    <sid>adm   SAP system administrator
    sqd<sid>   MaxDB database owner
    sdb        MaxDB software owner, only when the SID has a local sqd<sid> (runs on MaxDB).
               Shared by every MaxDB on the host: changing it for one SID changes it for all.
    ora<sid>   Oracle database owner
    oracle     Oracle software owner, only when the SID has a local ora<sid> (runs on Oracle).
               Shared by every Oracle database on the host: changing it for one SID changes
               it for all of them.

  Version: 1.2.0 (2026-12-29)
  History:
    1.0.0 - 2026-12-28 - <sid>adm only.
    1.1.0 - 2026-12-28 - Also sqd<sid> and sdb, with the same password.
    1.2.0 - 2026-12-29 - Also ora<sid> and oracle, with the same password.

  The password is passed as a hash, never in clear text (pillar data is visible in the
  process list, the shell history and the Salt job cache). Generate it on the master:
    openssl passwd -6          (asks for the password, prints $6$...)

  Examples:
    # Preview (nothing is changed)
    salt '<minion>' state.apply sap_sidadm_password pillar='{"SID": "PRD", "password_hash": "$6$..."}' test=True
    # Change prdadm (and sqdprd / sdb or oraprd / oracle if they exist)
    salt '<minion>' state.apply sap_sidadm_password pillar='{"SID": "PRD", "password_hash": "$6$..."}'
    # Change every <sid>adm of the instances detected on the minion
    salt '<minion>' state.apply sap_sidadm_password pillar='{"SID": "all", "password_hash": "$6$..."}'
    # Only list the detected SIDs / <sid>adm users
    salt '<minion>' state.apply sap_sidadm_password pillar='{"SID": "list"}'

  Pillar:
    SID            (required) SID, all (every detected SID) or list (show detected SIDs, change nothing)
    password_hash  (required unless SID=list) crypt hash: $6$ (SHA-512), $5$ (SHA-256) or $y$ (yescrypt)
-#}
{%- set sapservices = '/usr/sap/sapservices' %}
{%- set sid_req = salt['pillar.get']('SID', '') | string | upper %}
{%- set password_hash = salt['pillar.get']('password_hash', '') | string %}

{#- SIDs of the instances in sapservices (comment lines skipped), in file order #}
{%- set detected = [] %}
{%- if salt['file.file_exists'](sapservices) %}
{%-   for line in salt['file.read'](sapservices).splitlines() %}
{%-     if not line.strip().startswith('#') %}
{%-       set m = line | regex_search('/usr/sap/([A-Za-z0-9]{3})/SYS/profile/') %}
{%-       if m and (m[0] | upper) not in detected %}
{%-         do detected.append(m[0] | upper) %}
{%-       endif %}
{%-     endif %}
{%-   endfor %}
{%- endif %}

{#- Users per SID, and users shared by every database of a type on the host:
    the shared user is included only when one of the SIDs has a local per-SID user of that type #}
{%- set per_sid = ['adm', 'sqd', 'ora'] %}
{%- set shared = {'sqd': 'sdb', 'ora': 'oracle'} %}

{#- Local users (in /etc/passwd) of a list of SIDs, per-SID users first, then shared ones #}
{%- macro local_users_of(sids) -%}
{%-   set found = [] %}
{%-   for sid in sids %}
{%-     for kind in per_sid %}
{%-       set user = (sid | lower ~ 'adm') if kind == 'adm' else (kind ~ (sid | lower)) %}
{%-       if salt['file.search']('/etc/passwd', '^' ~ user ~ ':') %}{% do found.append(user) %}{% endif %}
{%-     endfor %}
{%-   endfor %}
{%-   for kind, user in shared | dictsort %}
{%-     if (' ' ~ kind) in (' ' ~ found | join(' ')) and salt['file.search']('/etc/passwd', '^' ~ user ~ ':') %}
{%-       do found.append(user) %}
{%-     endif %}
{%-   endfor %}
{{- found | join(' ') }}
{%- endmacro %}

{%- set selected = detected if sid_req == 'ALL' else ([sid_req] if sid_req in detected else []) %}
{%- set targets = local_users_of(selected).split() %}
{#- For the error message: every user that was looked for #}
{%- set candidates = [] %}
{%- for sid in selected %}
{%-   do candidates.extend([sid | lower ~ 'adm', 'sqd' ~ (sid | lower), 'ora' ~ (sid | lower)]) %}
{%- endfor %}
{#- For SID=list: every local user of the detected SIDs #}
{%- set local_users = local_users_of(detected).split() %}
{%- set hash_ok = password_hash[:3] in ['$6$', '$5$', '$y$'] and password_hash.count('$') >= 3 %}

{%- if not detected %}
sap_sidadm_password_no_instances:
  test.fail_without_changes:
    - name: "No SAP instances detected in {{ sapservices }}. Nothing to change."

{%- elif sid_req == 'LIST' %}
sap_sidadm_password_list:
  test.succeed_without_changes:
    - name: "Detected SIDs: {{ detected | join(', ') }}. Local users that would be changed: {{ local_users | join(', ') or 'none' }}"

{%- elif not sid_req %}
sap_sidadm_password_no_sid:
  test.fail_without_changes:
    - name: "Pillar SID is required (a SID, all or list). Detected SIDs: {{ detected | join(', ') }}"

{%- elif sid_req != 'ALL' and sid_req not in detected %}
sap_sidadm_password_unknown_sid:
  test.fail_without_changes:
    - name: "SID {{ sid_req }} is not an SAP instance on this minion. Detected SIDs: {{ detected | join(', ') }}"

{%- elif not targets %}
sap_sidadm_password_not_local:
  test.fail_without_changes:
    - name: "None of {{ candidates | join(', ') }} is a local user in /etc/passwd (LDAP/AD users?). Nothing changed."

{%- elif not hash_ok %}
sap_sidadm_password_bad_hash:
  test.fail_without_changes:
    - name: "Pillar password_hash missing or not a crypt hash ($6$, $5$ or $y$). Generate it with: openssl passwd -6"

{%- else %}
{%-   for user in targets %}
sap_sidadm_password_{{ user }}:
  user.present:
    - name: {{ user }}
    - password: '{{ password_hash }}'
    - enforce_password: True
{%-   endfor %}
{%- endif %}
