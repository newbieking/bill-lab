FROM node:22-alpine

WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev
COPY server.js ./
COPY web ./web

EXPOSE 8787
CMD ["npm", "start"]
