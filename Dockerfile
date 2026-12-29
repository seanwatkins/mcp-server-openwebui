FROM ubuntu:24.04

LABEL description="Lisp-native MCP server for Open WebUI (and Claude)"
LABEL version="1.1"

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    sbcl \
    curl \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Install Quicklisp into /quicklisp for root
RUN curl -sL https://beta.quicklisp.org/quicklisp.lisp -o /tmp/quicklisp.lisp \
    && sbcl --non-interactive \
        --load /tmp/quicklisp.lisp \
        --eval "(quicklisp-quickstart:install :path \"/quicklisp/\")" \
        --eval "(quit)" \
    && rm -f /tmp/quicklisp.lisp

RUN echo '(load "/quicklisp/setup.lisp")' > /root/.sbclrc

# Pre-load dependencies so startup is fast
RUN sbcl --non-interactive \
    --eval "(load \"/quicklisp/setup.lisp\")" \
    --eval "(ql:quickload '(:hunchentoot :dexador :yason :cl-base64 :ironclad :cl-ppcre :uiop :usocket :bordeaux-threads) :silent t)" \
    --eval "(quit)"

WORKDIR /app

COPY mcp-server.lisp /app/mcp-server.lisp
COPY tools.lisp /app/tools.lisp

RUN mkdir -p /app/data /data/projects

ENV MCP_PORT=8765 \
    MCP_BIND=0.0.0.0 \
    MCP_ROOT=/data/projects \
    MCP_ENDPOINT=/mcp \
    TOOLS_FILE=/app/tools.lisp \
    TOOLS_SAVE_FILE=/app/data/saved-tools.lisp \
    LOG_FILE=/app/data/mcp-server.log

VOLUME ["/app/data"]
EXPOSE 8765

CMD ["/bin/sh", "-c", "exec sbcl --non-interactive --load /app/mcp-server.lisp"]
