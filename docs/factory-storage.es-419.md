# Almacenamiento de fábrica: ROCK 5B+, Orange Pi 5+ y mini-PC x86

La imagen de fábrica de 10 GiB está diseñada para tarjetas de 16 GB o más [PARTIAL]. Conserva dos particiones raíz de 4 GiB y una de arranque de 256 MiB. Cada raíz debe conservar al menos 512 MiB libres reales. Una tarjeta más grande aumenta el espacio para datos, no para paquetes del sistema.

## Capacidad mínima medida

El primer inicio y la verificación previa al flasheo en RK3588 requieren al menos 15,000,000,000 bytes medidos. La partición de datos pasa de unos 1.73 GiB en RK3588 o 1.75 GiB en x86 a por lo menos 5.7 GiB antes de descontar el espacio del sistema de archivos. Si queda menos de 1 GiB libre, la nueva imagen bloquea la preparación de actualizaciones, no el uso normal ni la confirmación del inicio.

El flujo de publicación de imágenes firmadas incluye las dos placas RK3588, no x86. Verifica por separado la partición EFI de x86 en `/boot/efi` y la partición FAT de RK3588 en `/boot`. La primera empieza en 1 MiB y la segunda en 16 MiB. La imagen A/B de x86 debe incluir el sistema en ambas particiones raíz porque GRUB puede elegir B si falla el primer inicio. Las pruebas usan una copia con al menos 16 GiB de capacidad virtual. Ni la revisión de las particiones ni un inicio simulado sustituyen la prueba de arranque EFI en hardware.

## Recuperación y pruebas antes de publicar

Solo la imagen de fábrica incluye `grow.dat` en la partición FAT. El servicio verifica el disco y sus particiones antes de ampliar la última. Comprueba el tamaño que reconoce el kernel antes de reparar o montar la partición. La migración verifica ext4 y sincroniza los datos antes de borrar el marcador. Las actualizaciones OTA no agregan el marcador ni cambian el tamaño de las particiones existentes.

Sin `grow.dat`, la partición de datos debe medir al menos 2 GiB. Si es más pequeña, el sistema no la monta automáticamente ni confirma el arranque. Se verifica el tamaño total, no el espacio libre. No crees el marcador a mano. Si acabas de flashear la imagen, verifícala y vuelve a flashearla. Si ya usabas la instalación, respalda tus datos antes de intentar recuperarla.

Si se interrumpe el proceso, revisa `ceralive-grow-data.service`, `systemd-growfs@data.service` y `ceralive-migrate-data.service` desde una consola local. Si el disco sigue íntegro y conserva el marcador, el proceso se repite al arrancar. No fuerces la confirmación. Si la tabla GPT se dañó, rescata los archivos antes de volver a flashear.

Antes de publicar, prueba la imagen firmada en tarjetas de capacidad mínima y mayor: primer arranque, reinicio, cortes de energía durante ambas ampliaciones, integridad del cargador y las raíces, conservación de ajustes, actualización y reversión. Repite la actualización OTA en una instalación v2 sin marcador y compara las tablas de particiones. Las pruebas locales no sustituyen estas verificaciones.
