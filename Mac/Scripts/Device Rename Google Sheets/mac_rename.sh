#!/bin/bash

#########################################################################################################
# License Information
#
# IMPORTANT:  This software is supplied to you by Mobidelio in
# consideration of your agreement to the following terms, and your use, installation,
# modification or redistribution of this Mobidelio software constitutes acceptance of these
# terms.  If you do not agree with these terms, please do not use or install this Mobidelio
# software.
#
# This script is licensed to you as part of the MobileNow Management subscription. Mobidelio
# grants you a non-transferable, non-exclusive license to use this script for the duration of the
# subscription. If you'd like updates or support sign up at https://www.mobidelio.com or
# email getsupport@mobidelio.com for more details
#
# You SHOULD NOT redistribute this source code with or without modification.
#
# The Mobidelio Software is provided by Mobidelio on an "AS IS" basis.  Mobidelio
# MAKES NO WARRANTIES, EXPRESS OR IMPLIED, INCLUDING WITHOUT LIMITATION THE IMPLIED WARRANTIES OF
# NON-INFRINGEMENT, MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE, REGARDING THE
# Mobidelio SOFTWARE OR ITS USE AND OPERATION ALONE OR IN COMBINATION WITH YOUR PRODUCTS.
#
# IN NO EVENT SHALL Mobidelio BE LIABLE FOR ANY SPECIAL, INDIRECT, INCIDENTAL OR CONSEQUENTIAL
# DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS
# OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) ARISING IN ANY WAY OUT OF THE USE,
# REPRODUCTION, MODIFICATION AND/OR DISTRIBUTION OF THE Mobidelio SOFTWARE, HOWEVER CAUSED AND
# WHETHER UNDER THEORY OF CONTRACT, TORT (INCLUDING NEGLIGENCE), STRICT LIABILITY OR
# OTHERWISE, EVEN IF Mobidelio HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
#
#########################################################################################################

# Code by Professional Services, Mobidelio
# Created: November 27, 2026
# Changelog: 
# Support: macOS 15.x and later

# Description: Renames this Mac using a Google Sheet as the source of computer names.
#
# Jamf Pro script parameters ($1-$3 are reserved by Jamf):
#   $4  Client ID
#   $5  Client Secret
#   $6  Refresh Token
#   $7  Spreadsheet ID   (from the URL: /spreadsheets/d/<ID>/edit)
#   $8  Sheet Name       (tab name; empty = first visible tab)
#   $9  Serial Column    (column letter; empty = B)
#   $10 Name Column      (column letter; empty = C)

CLIENT_ID="$4"
CLIENT_SECRET="$5"
REFRESH_TOKEN="$6"
SPREADSHEET_ID="$7"
SHEET_NAME="$8"
SERIAL_COLUMN=$(tr '[:lower:]' '[:upper:]' <<<"${9:-B}" | tr -d ' ')
NAME_COLUMN=$(tr '[:lower:]' '[:upper:]' <<<"${10:-C}" | tr -d ' ')

# ---- Helpers ----
fail() { echo "ERROR: $*"; exit 1; }

# json_get <json> <key path> [format]: reads one value from a JSON response
json_get() { plutil -extract "$2" "${3:-raw}" -o - - <<<"$1" 2>/dev/null; }

# ---- Pre-flight checks ----
[[ $EUID -eq 0 ]] || fail "This script must run as root."
for var in CLIENT_ID CLIENT_SECRET REFRESH_TOKEN SPREADSHEET_ID; do
  [[ -n "${!var}" ]] || fail "$var is empty. Check the script parameters in the Jamf Pro policy."
done
for col in "$SERIAL_COLUMN" "$NAME_COLUMN"; do
  [[ "$col" =~ ^[A-Z]{1,3}$ ]] || fail "'$col' is not a valid column letter. Check parameters 9 and 10."
done
[[ "$SERIAL_COLUMN" != "$NAME_COLUMN" ]] || fail "The serial and name columns must be different."

# ---- 1. Serial number ----
serial=$(ioreg -c IOPlatformExpertDevice -d 2 | awk -F'"' '/IOPlatformSerialNumber/ {print $(NF-1)}')
[[ -n "$serial" ]] || fail "Could not read the serial number."
echo "Serial number: $serial"

# ---- 2. Connect to Google ----
response=$(curl -sS --max-time 30 --retry 3 "https://oauth2.googleapis.com/token" \
  --data-urlencode "client_id=$CLIENT_ID" \
  --data-urlencode "client_secret=$CLIENT_SECRET" \
  --data-urlencode "refresh_token=$REFRESH_TOKEN" \
  --data-urlencode "grant_type=refresh_token" 2>&1) \
  || fail "Could not reach Google's token service: $response"

access_token=$(json_get "$response" access_token) \
  || fail "Google rejected the credentials: $response"

# ---- 3. Look for the serial number in the serial column ----
prefix=""
q="'"
[[ -n "$SHEET_NAME" ]] && prefix="${q}${SHEET_NAME//$q/$q$q}${q}!"

sheet=$(curl -sS --max-time 30 --retry 3 -G \
  "https://sheets.googleapis.com/v4/spreadsheets/$SPREADSHEET_ID/values:batchGet" \
  -H "Authorization: Bearer $access_token" \
  --data-urlencode "ranges=${prefix}${SERIAL_COLUMN}:${SERIAL_COLUMN}" \
  --data-urlencode "ranges=${prefix}${NAME_COLUMN}:${NAME_COLUMN}" \
  --data-urlencode "majorDimension=COLUMNS" 2>&1) \
  || fail "Could not reach the Google Sheets API: $sheet"

error=$(json_get "$sheet" error.message) && fail "Google Sheets: $error"

# valueRanges.0 is the serial column and valueRanges.1 is the name column
serials=$(json_get "$sheet" valueRanges.0.values.0 xml1) || fail "Column $SERIAL_COLUMN is empty."

rows=$(awk -v serial="$serial" '
  /<string>/ {
    gsub(/<[^>]*>|[ \t\r]/, "")
    if (toupper($0) == toupper(serial)) print row + 0
    row++
  }' <<<"$serials")
[[ -n "$rows" ]] || fail "Serial $serial was not found in the sheet."

# ---- 4. Take the computer name from the name column ----
new_name=""
for row in $rows; do
  name=$(json_get "$sheet" "valueRanges.1.values.0.$row") || continue
  name=$(tr -s ' \t\r\n' ' ' <<<"$name" | sed 's/^ //; s/ $//')
  [[ -n "$name" ]] || continue
  [[ -z "$new_name" || "$new_name" == "$name" ]] \
    || fail "Serial $serial has several different names: '$new_name' and '$name'."
  new_name="$name"
done
[[ -n "$new_name" ]] || fail "Serial $serial has no computer name in column $NAME_COLUMN."

# ---- 5. Rename the Mac ----
# Network names only allow letters, digits and hyphens (max 63 characters).
host_name=$(sed 's/á/a/g; s/é/e/g; s/í/i/g; s/ó/o/g; s/ú/u/g; s/ü/u/g; s/ñ/n/g
    s/Á/A/g; s/É/E/g; s/Í/I/g; s/Ó/O/g; s/Ú/U/g; s/Ü/U/g; s/Ñ/N/g; s/[ _.]/-/g' <<<"$new_name" \
  | tr -cd 'A-Za-z0-9-' | tr -s '-' | cut -c1-63 | sed 's/^-//; s/-$//')
[[ -n "$host_name" ]] || fail "'$new_name' cannot be converted to a valid host name."

if [[ "$(scutil --get ComputerName 2>/dev/null)" == "$new_name" &&
      "$(scutil --get LocalHostName 2>/dev/null)" == "$host_name" &&
      "$(scutil --get HostName 2>/dev/null)" == "$host_name" ]]; then
  echo "Already named '$new_name'. Nothing to do."
  exit 0
fi

scutil --set ComputerName  "$new_name"  || fail "Could not set ComputerName."
scutil --set LocalHostName "$host_name" || fail "Could not set LocalHostName."
scutil --set HostName      "$host_name" || fail "Could not set HostName."
dscacheutil -flushcache

echo "Renamed to '$new_name' (host name: $host_name)."
