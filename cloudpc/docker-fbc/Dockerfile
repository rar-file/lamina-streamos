# INTERNAL EXPERIMENT ONLY. NEVER SHIPPED, NEVER SOLD, NEVER USED FOR A COMMERCIAL SERVICE.
# (docs/cloudpc-nvfbc-experiment.md) The legal cloud PC image + Sunshine's NvFBC capture, which on a
# GeForce card needs NVIDIA's libnvidia-fbc patched (keylase/nvidia-patch patch-fbc.sh, the published
# script, pinned). The patch is applied to a COPY of the server's library inside this image only;
# the server's own driver files are never modified. NVIDIA's driver licence forbids modifying its
# binaries (s2.3, s2.6): this image exists to measure the limits on our own box, on the owner's
# informed decision of 4 Dec 2026. Works only with driver 595.99.02 (the server's).
FROM lamina-cloudpc:mint22
LABEL dev.lamina.internal-only="NvFBC experiment: a patched copy of NVIDIA libnvidia-fbc 595.99.02. Not for any commercial or sold service."
COPY libnvidia-fbc.so.595.99.02 patch-fbc.sh /tmp/fbc/
RUN cp /tmp/fbc/libnvidia-fbc.so.595.99.02 /usr/lib/x86_64-linux-gnu/ \
 && bash /tmp/fbc/patch-fbc.sh -d 595.99.02 \
 && ln -sf libnvidia-fbc.so.595.99.02 /usr/lib/x86_64-linux-gnu/libnvidia-fbc.so.1 \
 && ln -sf libnvidia-fbc.so.1 /usr/lib/x86_64-linux-gnu/libnvidia-fbc.so \
 && rm -rf /tmp/fbc /opt/nvidia/libnvidia-fbc-backup
