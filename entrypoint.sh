#!/bin/sh

APP_ENV="${ENV:-${APP_ENV:-production}}"
DB_HOST="${DB_HOST:-${MYSQLHOST:-db}}"
DB_PORT="${DB_PORT:-${MYSQLPORT:-3306}}"
DB_USER="${DB_USER:-${MYSQLUSER:-root}}"
DB_PASS="${DB_PASS:-${MYSQLPASSWORD:-}}"
DB_NAME="${DB_NAME:-${MYSQLDATABASE:-senayan}}"

export DB_HOST DB_PORT DB_USER DB_PASS DB_NAME

# Write environment variables to env.php
cat <<EOF >/var/www/html/config/env.php
<?php
\$env = "${APP_ENV}";
\$conditional_environment = "${APP_ENV}";
\$based_on_ip = false;
\$range_ip = [''];
if (\$based_on_ip) {
    if (array_key_exists('HTTP_X_FORWARDED_FOR', \$_SERVER) && in_array(\$_SERVER['HTTP_X_FORWARDED_FOR'], \$range_ip)) {
        \$env = \$conditional_environment;
    } else if (in_array(\$_SERVER['REMOTE_ADDR'], \$range_ip)) {
        \$env = \$conditional_environment;
    }   
}
EOF

echo "PHP configuration file created: /var/www/html/config/env.php"

# Write environment variables to database.php
cat <<EOF >/var/www/html/config/database.php
<?php
return [
    'default_profile' => 'SLiMS',
    'proxy' => false,
    'nodes' => [
        'SLiMS' => [
            'host' => '${DB_HOST}',
            'database' => '${DB_NAME}',
            'port' => '${DB_PORT}',
            'username' => '${DB_USER}',
            'password' => '${DB_PASS}',
            'options' => [
                'storage_engine' => 'MyISAM'
            ]
        ]
    ]
];
EOF

echo "PHP configuration file created: /var/www/html/config/database.php"

# Wait for database to be ready
echo "Waiting for database (${DB_HOST}:${DB_PORT}/${DB_NAME}) to be ready..."
until php -r "
\$conn = @new mysqli(getenv('DB_HOST'), getenv('DB_USER'), getenv('DB_PASS'), getenv('DB_NAME'), (int)getenv('DB_PORT'));
exit(\$conn->connect_error ? 1 : 0);
" 2>/dev/null; do
    echo "  Database not ready, retrying in 2s..."
    sleep 2
done
echo "Database is ready."

# Auto-seed database if empty (e.g. fresh Railway MySQL)
if [ -f "/var/www/html/railway_seed.sql" ]; then
    php -r "
    \$conn = new mysqli(getenv('DB_HOST'), getenv('DB_USER'), getenv('DB_PASS'), getenv('DB_NAME'), (int)getenv('DB_PORT'));
    \$res = \$conn->query(\"SHOW TABLES LIKE 'user'\");
    if (\$res && \$res->num_rows === 0) {
        echo 'Empty database detected. Importing railway_seed.sql...' . PHP_EOL;
        \$sql = file_get_contents('/var/www/html/railway_seed.sql');
        if (\$conn->multi_query(\$sql)) {
            do {
                if (\$r = \$conn->store_result()) { \$r->free(); }
            } while (\$conn->more_results() && \$conn->next_result());
        }
        if (\$conn->errno) {
            echo 'Seed warning: ' . \$conn->error . PHP_EOL;
        } else {
            echo 'Database seeded successfully!' . PHP_EOL;
        }
    } else {
        echo 'Database already initialized, skipping seed.' . PHP_EOL;
    }
    \$conn->close();
    "
fi

# Randomize admin password only if explicitly requested
INIT_FLAG="/var/www/html/files/.admin_initialized"
if [ "${RANDOMIZE_ADMIN_PASS:-false}" = "true" ] && [ ! -f "$INIT_FLAG" ]; then
    ADMIN_PASS=$(openssl rand -base64 12 | tr -dc 'A-Za-z0-9' | head -c 16)
    export ADMIN_PASS
    ADMIN_HASH=$(php -r "echo password_hash(getenv('ADMIN_PASS'), PASSWORD_BCRYPT);")
    export ADMIN_HASH

    php -r "
\$conn = new mysqli(getenv('DB_HOST'), getenv('DB_USER'), getenv('DB_PASS'), getenv('DB_NAME'), (int)getenv('DB_PORT'));
if (\$conn->connect_error) {
    echo 'DB connection failed: ' . \$conn->connect_error . PHP_EOL;
    exit(1);
}
\$stmt = \$conn->prepare('UPDATE user SET passwd=? WHERE username=?');
\$hash = getenv('ADMIN_HASH');
\$user = 'admin';
\$stmt->bind_param('ss', \$hash, \$user);
\$stmt->execute();
\$stmt->close();
\$conn->close();
"
    touch "$INIT_FLAG"
    unset ADMIN_HASH ADMIN_PASS
fi

# Fix reverse-proxy HTTPS and port detection (e.g. Railway) so redirects don't include internal :8080
cat <<'EOF' >/var/www/html/config/proxy_fix.php
<?php
if (isset($_SERVER['HTTP_X_FORWARDED_PROTO']) && $_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    $_SERVER['HTTPS'] = 'on';
    $_SERVER['SERVER_PORT'] = 443;
}
EOF
echo "auto_prepend_file=/var/www/html/config/proxy_fix.php" >/usr/local/etc/php/conf.d/proxy-fix.ini

# Ensure Apache (www-data) can write runtime config files like csp.php
chown -R www-data:www-data /var/www/html/config

# Adapt Apache to Railway dynamic PORT if provided
if [ -n "${PORT:-}" ] && [ "${PORT}" != "80" ]; then
    sed -i "s/Listen 80/Listen ${PORT}/g" /etc/apache2/ports.conf
    sed -i "s/<VirtualHost \*:80>/<VirtualHost *:${PORT}>/g" /etc/apache2/sites-available/000-default.conf
fi

# Start the PHP application
exec "$@"
