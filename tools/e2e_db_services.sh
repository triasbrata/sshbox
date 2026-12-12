#!/usr/bin/env bash
# e2e_db_services.sh: throwaway databases for the DB UI e2e job, each on a
# loopback port of the runner, plus a SQLite file in the e2e user's home. The
# app reaches them through the job's own sshd (tools/e2e_sshd.sh), as it
# would a real host: the database "address" is localhost on the SSH host.
#
#   PostgreSQL 16   55432  postgres / pgsecret      db jeansh
#   MySQL 8.4       53307  root / mysecret          db jeansh
#   MariaDB 11      53308  root / mysecret, ed / edsecret (ed25519)
#   Redis stack     56379  no password
#   MongoDB 7       57017  no password
#
# Needs docker and sqlite3 on the runner. Prints what is up; fails if a
# server does not answer in time.
set -euo pipefail

docker rm -f dbe2e-pg dbe2e-mysql dbe2e-maria dbe2e-redis dbe2e-mongo >/dev/null 2>&1 || true

docker run -d --name dbe2e-pg -p 127.0.0.1:55432:5432 \
  -e POSTGRES_PASSWORD=pgsecret -e POSTGRES_DB=jeansh postgres:16 >/dev/null
docker run -d --name dbe2e-mysql -p 127.0.0.1:53307:3306 \
  -e MYSQL_ROOT_PASSWORD=mysecret -e MYSQL_DATABASE=jeansh mysql:8.4 >/dev/null
docker run -d --name dbe2e-maria -p 127.0.0.1:53308:3306 \
  -e MARIADB_ROOT_PASSWORD=mysecret -e MARIADB_DATABASE=jeansh mariadb:11 >/dev/null
docker run -d --name dbe2e-redis -p 127.0.0.1:56379:6379 \
  redis/redis-stack-server:latest >/dev/null
docker run -d --name dbe2e-mongo -p 127.0.0.1:57017:27017 mongo:7 >/dev/null

wait_for() { # name, command...
  local name=$1; shift
  for _ in $(seq 90); do
    "$@" >/dev/null 2>&1 && { echo "$name is up"; return 0; }
    sleep 2
  done
  echo "::error::$name did not come up"; docker logs "dbe2e-$name" 2>&1 | tail -n 30 || true
  return 1
}
wait_for pg docker exec dbe2e-pg pg_isready -U postgres -d jeansh
wait_for mysql docker exec dbe2e-mysql mysql -uroot -pmysecret -e 'select 1'
wait_for maria docker exec dbe2e-maria mariadb -uroot -pmysecret -e 'select 1'
wait_for redis docker exec dbe2e-redis redis-cli ping
wait_for mongo docker exec dbe2e-mongo mongosh --quiet --eval 'db.runCommand({ping:1})'

# The same small shop in each SQL engine.
pgsql() { docker exec -i dbe2e-pg psql -U postgres -d jeansh -v ON_ERROR_STOP=1; }
pgsql <<'SQL'
CREATE TABLE people (id serial PRIMARY KEY, name text NOT NULL, age int, city text);
INSERT INTO people (name, age, city)
  SELECT 'person' || g, 20 + g % 40, CASE WHEN g % 2 = 0 THEN 'Oslo' ELSE 'Lima' END
  FROM generate_series(1, 250) g;
CREATE TABLE pets (id serial PRIMARY KEY, owner_id int REFERENCES people(id), name text);
INSERT INTO pets (owner_id, name) VALUES (1, 'rex'), (2, 'tom'), (1, 'fifi');
CREATE TABLE nokey (a int, b text);
INSERT INTO nokey VALUES (1, 'x'), (2, 'y');
CREATE TABLE formulas (id serial PRIMARY KEY, note text);
INSERT INTO formulas (note) VALUES ('=1+1'), ('plain');
SQL
mysql_shop='
CREATE TABLE people (id int AUTO_INCREMENT PRIMARY KEY, name varchar(40) NOT NULL, age int, city varchar(20));
INSERT INTO people (name, age, city) VALUES ("ann", 30, "Oslo"), ("bob", 41, "Lima"), ("cy", 25, "Oslo");
CREATE TABLE pets (id int AUTO_INCREMENT PRIMARY KEY, owner_id int, name varchar(20), FOREIGN KEY (owner_id) REFERENCES people(id));
INSERT INTO pets (owner_id, name) VALUES (1, "rex"), (2, "tom");
CREATE TABLE nokey (a int, b varchar(10));
INSERT INTO nokey VALUES (1, "x");'
docker exec dbe2e-mysql mysql -uroot -pmysecret jeansh -e "$mysql_shop"
docker exec dbe2e-maria mariadb -uroot -pmysecret jeansh -e "$mysql_shop"
docker exec dbe2e-maria mariadb -uroot -pmysecret -e "INSTALL SONAME 'auth_ed25519'" || true
docker exec dbe2e-maria mariadb -uroot -pmysecret -e \
  "CREATE USER 'ed'@'%' IDENTIFIED VIA ed25519 USING PASSWORD('edsecret'); GRANT ALL ON jeansh.* TO 'ed'@'%'"

# Redis: a tree, a hash with a TTL'd string beside it.
docker exec -i dbe2e-redis redis-cli <<'REDIS'
SET user:1 one
SET user:2 two
SET user:3 three
SET job:a {"a":1}
SET plain hello EX 3600
HSET h name ann age 3
RPUSH q a b c
SADD tags x y
ZADD board 1.5 p1 2 p2
REDIS

# MongoDB: shop.orders with 60 documents.
docker exec -i dbe2e-mongo mongosh --quiet <<'JS'
const shop = db.getSiblingDB('shop');
shop.orders.drop();
const docs = [];
for (let i = 1; i <= 60; i++) docs.push({n: i, status: i % 2 ? 'done' : 'pending', total: NumberInt(i * 10), customer: 'c' + (i % 5)});
shop.orders.insertMany(docs);
JS

# SQLite: a file in the e2e user's home, made by that user.
sudo -u e2e mkdir -p /home/e2e/db
sudo -u e2e sqlite3 /home/e2e/db/shop.sqlite <<'SQL'
CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER);
INSERT INTO people (name, age) VALUES ('ann', 30), ('bob', 41), ('cy', 25);
CREATE TABLE pets (id INTEGER PRIMARY KEY, owner_id INTEGER REFERENCES people(id), name TEXT);
INSERT INTO pets (owner_id, name) VALUES (1, 'rex');
SQL
sudo -u e2e cp /home/e2e/db/shop.sqlite /home/e2e/db/shop-copy.sqlite
echo "databases seeded"
