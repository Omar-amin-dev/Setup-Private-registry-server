required_plugins = %w(vagrant-hostmanager vagrant-vbguest)
plugins_to_install = required_plugins.select { |plugin| !Vagrant.has_plugin?(plugin) }

if !plugins_to_install.empty?
  puts "Installing plugins: #{plugins_to_install.join(', ')}"
  if system "vagrant plugin install #{plugins_to_install.join(' ')}"
    exec "vagrant #{ARGV.join(' ')}"
  else
    abort "Installation of one or more plugins has failed. Aborting."
  end
end

Vagrant.configure("2") do |config|

  config.hostmanager.enabled = true
  config.hostmanager.manage_host = true

  config.vm.define "registry" do |registry|
    registry.vm.box = "ubuntu/jammy64"
    registry.vm.hostname = "registry"
    registry.vm.network "private_network", ip: "192.168.56.11"
    registry.vm.provider "virtualbox" do |vb|
      vb.name = "registry"
      vb.memory = 2048
      vb.cpus = 2
      unless File.exist?("./registry-data.vdi")
        vb.customize ["createhd", "--filename", "./registry-data.vdi", "--size", 20480]
      end
      vb.customize ["storageattach", :id, "--storagectl", "SCSI", "--port", 2, "--device", 0, "--type", "hdd", "--medium", "./registry-data.vdi"]
    end

    registry.vbguest.auto_update = false

    registry.vm.provision "shell", path: "scripts/provision-registry.sh"
  end

end