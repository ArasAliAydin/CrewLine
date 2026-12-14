#!/bin/bash
# Starts the local test mysqld of the Linux sandbox (not needed on a normal MySQL installation).
mkdir -p /var/run/mysqld && chown mysql:mysql /var/run/mysqld
if ! mysqladmin ping 2>/dev/null | grep -q alive; then
  # a restarted sandbox can leave socket lock files of a dead server behind: remove them only when
  # no mysqld process is running
  if ! pgrep -x mysqld >/dev/null; then
    rm -f /var/run/mysqld/mysqld.sock /var/run/mysqld/mysqld.sock.lock \
          /var/run/mysqld/mysqlx.sock /var/run/mysqld/mysqlx.sock.lock
  fi
  (nohup mysqld --user=mysql > /tmp/mysqld.log 2>&1 &)
  for i in $(seq 1 60); do mysqladmin ping 2>/dev/null | grep -q alive && break; sleep 1; done
fi
mysqladmin ping
