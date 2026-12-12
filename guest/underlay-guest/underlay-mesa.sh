# Login shells get the same Mesa and Flatpak settings as systemd user
# services (/etc/environment.d/50-underlay-*.conf), so a compositor started
# from a login shell or by a display manager renders on the GPU too.
for _f in /etc/environment.d/50-underlay-mesa.conf /etc/environment.d/50-underlay-flatpak.conf; do
    [ -r "$_f" ] || continue
    while IFS='=' read -r _k _v; do
        case $_k in ''|\#*) continue ;; esac
        export "$_k=$_v"
    done < "$_f"
done
unset _f _k _v
