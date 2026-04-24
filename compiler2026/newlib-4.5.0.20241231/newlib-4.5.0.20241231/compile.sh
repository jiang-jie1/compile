tar zxf newlib.tar.gz
make clean && make distclean
./configure --target=riscv64-unknown-elf --disable-multilib --enable-newlib-io-c99-formats --enable-newlib-io-float --disable-newlib-supplied-syscalls --disable-newlib-multithreads --enable-malloc-debugging CFLAGS_FOR_TARGET="-misa-spec=2.2 -mcmodel=medany -march=rv64imfd -mabi=lp64d -ffreestanding -g"
make -j8
#./configure --target=riscv64-unknown-elf --disable-multilib --enable-newlib-io-c99-formats --disable-newlib-wide-orient --enable-newlib-global-stdio-streams --enable-newlib-nano-malloc CFLAGS_FOR_TARGET="-mcmodel=medany -mabi=lp64d -ffreestanding -g"
#./configure --target=riscv64-unknown-elf --disable-multilib --enable-newlib-io-c99-formats --disable-newlib-wide-orient --enable-newlib-global-stdio-streams --enable-newlib-nano-malloc CFLAGS_FOR_TARGET="-mcmodel=medany -mabi=lp64d -ffreestanding -g"
