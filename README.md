# Blesta bash installer
install-blesta.sh is a bash script installer. It should be run on a fresh minimal install
of AlmaLinux 8, 9, or 10.

1. Deploy a new minimal install of AlmaLinux 8, 9, or 10
2. Make sure your hostname, e.g. account.domain.com resolves to the server.
3. Run ./install-blesta.sh as root and Follow the prompts.

To run:
````
dnf install curl -y
curl -o install-blesta.sh https://raw.githubusercontent.com/blesta/install-blesta/main/install-blesta.sh
chmod +x install-blesta.sh
./install-blesta.sh
````

# What does the script do?
- Installs all dependencies
- Installs Apache, PHP 8.3, and MariaDB to recommended requirements.
- Installs Redis (AlmaLinux 8/9) or Valkey (AlmaLinux 10) listening on localhost only, and enables Blesta's Redis caching
- Configures firewalld to allow only SSH (22), HTTP (80), and HTTPS (443) ingress; all egress is allowed. MariaDB and Redis/Valkey are not reachable externally.
- Fetches a Let's Encrypt certificate via Certbot and enables automatic renewal
- Installs Blesta and sets a cron job

# Final Output
Final output will look something like the following:

Visit https://account.domain.com/admin/ to login to Blesta.
Here are your credentials, save them somewhere safe.
Username: admin
Password: z9aralEy

It's recommended you change your password after logging in.

# Upgrading PHP on an existing server
upgrade-php-82-to-83.sh upgrades a server that was deployed with an earlier version of install-blesta.sh
from PHP 8.2 to PHP 8.3. It requires Blesta 6.0 or later. The server must be able to reach its own
Blesta site, because the script tests it from the server itself: it will not start if, for example, the site
only accepts certain IP addresses. Take a backup or snapshot first, then run as root:
````
curl -o upgrade-php-82-to-83.sh https://raw.githubusercontent.com/blesta/install-blesta/main/upgrade-php-82-to-83.sh
chmod +x upgrade-php-82-to-83.sh
./upgrade-php-82-to-83.sh
````
Or, without prompts:
````
curl -fsSL https://raw.githubusercontent.com/blesta/install-blesta/main/upgrade-php-82-to-83.sh | bash -s -- --yes
````

What it does:
- Checks the installed Blesta version, using Blesta's manifest.json and upgrade mappings
- Installs PHP 8.3 next to PHP 8.2, with the same extensions and settings as install-blesta.sh
- Checks on the command line that PHP 8.3 has ionCube Loader 15 or later and every module that PHP 8.2 has, and stops if not
- Lists the settings that differ between the two versions. Settings you customized yourself are not migrated; add the ones you need to the files in /etc/opt/remi/php83
- Switches Apache (including the SSL virtual host created by Certbot) to PHP 8.3, then checks that Apache really runs PHP 8.3 and that Blesta responds as it did before. If not, the Apache configuration is restored and PHP 8.2 stays in use. For this check, a small PHP file with a random name is placed in the web root while the script runs
- Switches /usr/local/bin/php and the crontab of user blesta to PHP 8.3. If you pointed /usr/local/bin/php to something else, it is left alone
- Stops and masks the PHP 8.2 service, but leaves its packages installed. If another Apache virtual host still uses PHP 8.2, the service is left running

If it is interrupted, run it again to continue. The original of every file it changes is saved in
/root/php-upgrade-82-to-83-(date)-(random).

Options:
- `--yes`, `-y`: do not prompt. If the Blesta version cannot be determined, the script stops unless `--ignore-blesta-version` is also given
- `--ignore-blesta-version`: continue even if Blesta is older than 6.0, or its version cannot be determined
- `--remove-old`: remove the PHP 8.2 packages after a successful upgrade. Can also be used later, by running the script again. They are kept if Apache, cron or systemd files still refer to PHP 8.2. Rolling back is no longer possible afterwards
- `--rollback`: go back to PHP 8.2 (see below). Cannot be combined with `--remove-old`
- `--help`, `-h`: show the options

## Rolling back
As long as the PHP 8.2 packages are installed, you can go back to PHP 8.2 with:
````
./upgrade-php-82-to-83.sh --rollback
````
This restores the Apache configuration, /usr/local/bin/php and the crontab of user blesta exactly as they
were before the upgrade, and checks that the site works on PHP 8.2 as it did before. It is safe to run more than
once. It only undoes what the script itself changed: if you switched Apache by hand, switch it back by hand.
If you edited any of these after the upgrade, it asks before undoing your edits and saves a copy of them;
with `--yes` it stops instead. PHP 8.3 stays installed, but its service is stopped unless
something else uses it.
