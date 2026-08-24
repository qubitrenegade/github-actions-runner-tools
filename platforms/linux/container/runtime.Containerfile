ARG RUNNER_TOOLS_HELPER_IMAGE
ARG RUNNER_TOOLS_CONSUMER_IMAGE

FROM ${RUNNER_TOOLS_HELPER_IMAGE} AS runner_tools_helper
FROM ${RUNNER_TOOLS_CONSUMER_IMAGE}

# This stage deliberately contains no RUN instruction. The provider rejects a
# consumer input image with inherited ONBUILD instructions before starting this
# build. The remaining consumer filesystem, including its dynamic loader, is
# untrusted at runtime and is therefore never executed as container root. COPY
# restores the reviewed runner files, then both the image metadata and Podman
# create boundary select numeric UID/GID 1001. Podman also drops every
# capability and enables no-new-privileges before the entrypoint is executed.
ENV BASH_ENV="" \
    ENV="" \
    LD_LIBRARY_PATH="" \
    LD_PRELOAD=""
COPY --from=runner_tools_helper --chown=root:root /usr/local/libexec/runner-tools/ /usr/local/libexec/runner-tools/
COPY --from=runner_tools_helper --chown=root:root /home/runner/ /home/runner/
COPY --from=runner_tools_helper --chown=root:root /usr/local/bin/runner-tools-entrypoint /usr/local/bin/runner-tools-entrypoint

USER 1001:1001
ENTRYPOINT ["/usr/local/libexec/runner-tools/bash", "/usr/local/bin/runner-tools-entrypoint"]
CMD ["run"]
