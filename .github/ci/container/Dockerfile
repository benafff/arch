FROM docker.io/library/archlinux:base-devel@sha256:949ecb1661609ab7e8f6854ba03efd62792e7a796313738e94b040c095c20d91

ARG SOURCE_DATE_EPOCH
ENV SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH} \
    LANG=C.UTF-8 \
    PKGDEST=/home/builder/packages \
    SRCDEST=/home/builder/downloads \
    PKGEXT=.pkg.tar.zst

RUN useradd --create-home --user-group builder && \
    install -d -o builder -g builder /home/builder/packaging /home/builder/packages /home/builder/downloads

WORKDIR /home/builder/packaging
COPY --chown=builder:builder packaging/ ./
RUN pacman -Syu --needed --noconfirm sudo zstd && \
    printf '%s\n' 'builder ALL=(root) NOPASSWD: /usr/bin/pacman' > /etc/sudoers.d/makepkg && \
    chmod 0440 /etc/sudoers.d/makepkg && \
    runuser -u builder -- makepkg --syncdeps --nobuild --noextract --noconfirm && \
    pacman -Scc --noconfirm

COPY .github/ci/container/run.sh /usr/local/bin/run-build
COPY .github/ci/audit.sh /usr/local/lib/build-audit.sh
ENTRYPOINT ["/bin/bash", "/usr/local/bin/run-build"]
