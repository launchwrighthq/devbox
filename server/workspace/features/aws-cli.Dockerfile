# AWS CLI v2, from the vendor's zip, because v2 is not packaged by the
# distribution at all and the packaged awscli answers to the same `aws` command
# while speaking v1 syntax.
#
# curl and ca-certificates come from the base. unzip does not, and this fragment
# installs it: this feature is the only thing in the manifest that unpacks a zip,
# and it is not a default, so a base that carried unzip carried it for every
# workspace that never asked for aws.
#
# The asset names x86_64. On another architecture the download is not a zip, the
# unzip fails, and the build stops here rather than producing an image whose aws
# is missing or wrong.
RUN apt-get update && apt-get install -y unzip \
    && rm -rf /var/lib/apt/lists/*

RUN curl -sS "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip \
    && unzip -q /tmp/awscliv2.zip -d /tmp \
    && /tmp/aws/install \
    && rm -rf /tmp/awscliv2.zip /tmp/aws
