FROM docker.io/library/node:24-slim

ENV NODE_ENV=production

WORKDIR /app
COPY package.json package-lock.json build.mjs ./
COPY web ./web
RUN npm ci && npm run build && npm prune --omit=dev && npm cache clean --force

COPY --chown=node:node *.mjs *.cjs limits.yaml ./
COPY --chown=node:node tests ./tests

USER 1000:1000
EXPOSE 8786
CMD ["node", "/app/main.mjs"]
