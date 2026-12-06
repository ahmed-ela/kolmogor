FROM docker.io/library/node:24-slim AS assets
WORKDIR /src
COPY package.json package-lock.json build.mjs ./
COPY web ./web
RUN npm ci && node build.mjs

FROM docker.io/library/node:24-slim
ENV NODE_ENV=production
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force

COPY --chown=node:node *.mjs *.cjs limits.yaml ./
COPY --chown=node:node web ./web
COPY --chown=node:node tests ./tests
COPY --from=assets --chown=node:node /src/public ./public

USER 1000:1000
EXPOSE 8786
CMD ["node", "/app/main.mjs"]
