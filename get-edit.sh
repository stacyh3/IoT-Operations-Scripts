EDIT_VERSION=$(curl -s "https://api.github.com/repos/microsoft/edit/releases/latest" | grep -Po '"tag_name": "v\K[0-9.]+')
wget -qO edit.tar.gz https://github.com/microsoft/edit/releases/latest/download/edit-$EDIT_VERSION-x86_64-linux-gnu.tar.gz
sudo tar xzf edit.tar.gz -C /usr/local/bin edit
rm -rf edit.tar.gz