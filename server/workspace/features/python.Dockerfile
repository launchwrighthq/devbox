# python3, its venv module and pip. venv is a separate Debian package: a python3
# without it fails at `python3 -m venv`, which is the first line of a dev setup
# rather than something a test reaches, so the failure lands before any gate
# output exists to read.
RUN apt-get update && apt-get install -y python3 python3-pip python3-venv \
    && rm -rf /var/lib/apt/lists/*

# uv, because a project's dev setup is `uv venv` followed by
# `uv pip install -e ".[dev]"`. UV_INSTALL_DIR puts it in /usr/local/bin: the
# installer's default is under the invoking user's home, which is root's here,
# and the gate runs as dev and would never find it.
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh
