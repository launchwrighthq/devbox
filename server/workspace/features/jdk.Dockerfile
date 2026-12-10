# Temurin JDK 21 (LTS), for a JVM project that compiles and runs its tests in the gate.
# The android-sdk feature needs it ahead of it, because sdkmanager is a JVM tool.
#
# A tarball, not the Adoptium apt repo, so the version is pinned exactly and no apt
# source can float it. The build is named in the URL; jdk.probe pins the same major so
# a silently different JDK is a FAIL rather than a green image a project cannot use.
RUN set -eux; \
    curl -fsSL -o /tmp/jdk.tgz \
      'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.5%2B11/OpenJDK21U-jdk_x64_linux_hotspot_21.0.5_11.tar.gz'; \
    mkdir -p /opt/jdk; \
    tar -xzf /tmp/jdk.tgz -C /opt/jdk --strip-components=1; \
    rm -f /tmp/jdk.tgz; \
    ln -sf /opt/jdk/bin/java /usr/local/bin/java; \
    ln -sf /opt/jdk/bin/javac /usr/local/bin/javac; \
    ln -sf /opt/jdk/bin/jar /usr/local/bin/jar
ENV JAVA_HOME=/opt/jdk
