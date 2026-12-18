package io.github.danielbowne.appliedcc;

import appeng.api.config.Actionable;
import appeng.api.implementations.blockentities.IChestOrDrive;
import appeng.api.networking.IGrid;
import appeng.api.networking.IGridNode;
import appeng.api.networking.IInWorldGridNodeHost;
import appeng.api.networking.crafting.CalculationStrategy;
import appeng.api.networking.crafting.CraftingJobStatus;
import appeng.api.networking.crafting.ICraftingCPU;
import appeng.api.networking.crafting.ICraftingService;
import appeng.api.networking.crafting.ICraftingSimulationRequester;
import appeng.api.networking.energy.IEnergyService;
import appeng.api.networking.security.IActionSource;
import appeng.api.parts.IPartHost;
import appeng.api.stacks.AEFluidKey;
import appeng.api.stacks.AEItemKey;
import appeng.api.stacks.AEKey;
import appeng.api.stacks.AEKeyType;
import appeng.api.storage.AEKeyFilter;
import appeng.api.storage.MEStorage;
import appeng.api.storage.cells.StorageCell;
import com.mojang.logging.LogUtils;
import dan200.computercraft.api.lua.IArguments;
import dan200.computercraft.api.lua.LuaException;
import dan200.computercraft.api.lua.LuaFunction;
import dan200.computercraft.api.lua.MethodResult;
import dan200.computercraft.api.peripheral.GenericPeripheral;
import dan200.computercraft.api.peripheral.IComputerAccess;
import dan200.computercraft.api.peripheral.IPeripheral;
import dan200.computercraft.api.peripheral.PeripheralType;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.Registries;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.Identifier;
import net.minecraft.tags.TagKey;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.neoforged.neoforge.capabilities.BlockCapability;
import net.neoforged.neoforge.capabilities.Capabilities;
import net.neoforged.neoforge.transfer.ResourceHandler;
import net.neoforged.neoforge.transfer.fluid.FluidResource;
import net.neoforged.neoforge.transfer.item.ItemResource;
import net.neoforged.neoforge.transfer.resource.Resource;
import net.neoforged.neoforge.transfer.transaction.Transaction;
import org.slf4j.Logger;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.function.Function;
import java.util.function.Predicate;

/**
 * Generic peripheral attached to every AE2 block that hosts a grid node (controller, interface,
 * drive, energy acceptor, cable bus...). Method names follow Advanced Peripherals' ME Bridge where
 * they overlap: peripheral.find("me_bridge").
 */
public final class MeBridgeMethods implements GenericPeripheral {
    private static final Logger LOG = LogUtils.getLogger();
    private static final long DEFAULT_ITEM_COUNT = 64;
    private static final long DEFAULT_FLUID_COUNT = 1000;

    @Override
    public String id() {
        return AppliedCC.MOD_ID + ":me_bridge";
    }

    @Override
    public PeripheralType getType() {
        return PeripheralType.ofType("me_bridge");
    }

    // ---------------------------------------------------------------- status

    @LuaFunction(mainThread = true)
    public boolean isConnected(IInWorldGridNodeHost host) throws LuaException {
        return grid(host) != null;
    }

    @LuaFunction(mainThread = true)
    public boolean isOnline(IInWorldGridNodeHost host) throws LuaException {
        checkAllowed(host);
        IGridNode node = node(host);
        return node != null && node.isOnline();
    }

    // ---------------------------------------------------------------- listing

    @LuaFunction(value = {"getItems", "listItems"}, mainThread = true)
    public MethodResult getItems(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Filter f = Filter.opt(args, 0, DEFAULT_ITEM_COUNT);
        return list(host, k -> k instanceof AEItemKey && f.matches(k));
    }

    @LuaFunction(value = {"getFluids", "listFluids"}, mainThread = true)
    public MethodResult getFluids(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Filter f = Filter.opt(args, 0, DEFAULT_FLUID_COUNT);
        return list(host, k -> k instanceof AEFluidKey && f.matches(k));
    }

    /** Every stored key of every AE2 key type (items, fluids, and whatever add-ons register, such as FE). */
    @LuaFunction(value = {"getResources", "listResources"}, mainThread = true)
    public MethodResult getResources(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Filter f = Filter.opt(args, 0, DEFAULT_ITEM_COUNT);
        return list(host, f::matches);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getResource(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return one(host, Filter.reqResource(args, 0, DEFAULT_ITEM_COUNT), AEKey.class);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getItem(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return one(host, Filter.req(args, 0, DEFAULT_ITEM_COUNT), AEItemKey.class);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getFluid(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return one(host, Filter.req(args, 0, DEFAULT_FLUID_COUNT), AEFluidKey.class);
    }

    @LuaFunction(value = {"getCraftableItems", "listCraftableItems"}, mainThread = true)
    public MethodResult getCraftableItems(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return craftables(host, AEItemKey.filter(), Filter.opt(args, 0, DEFAULT_ITEM_COUNT));
    }

    @LuaFunction(value = {"getCraftableFluids", "listCraftableFluids"}, mainThread = true)
    public MethodResult getCraftableFluids(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return craftables(host, AEFluidKey.filter(), Filter.opt(args, 0, DEFAULT_FLUID_COUNT));
    }

    // ---------------------------------------------------------------- crafting

    @LuaFunction(mainThread = true)
    public MethodResult isCraftable(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return craftableCheck(host, args, AEKey.class);
    }

    @LuaFunction(mainThread = true)
    public MethodResult isItemCraftable(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return craftableCheck(host, args, AEItemKey.class);
    }

    @LuaFunction(mainThread = true)
    public MethodResult isFluidCraftable(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        return craftableCheck(host, args, AEFluidKey.class);
    }

    @LuaFunction(value = {"isCrafting", "isItemCrafting"}, mainThread = true)
    public MethodResult isCrafting(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(false);
        Filter f = Filter.req(args, 0, 1);
        for (ICraftingCPU cpu : grid.getCraftingService().getCpus()) {
            CraftingJobStatus st = cpu.getJobStatus();
            if (st != null && f.matches(st.crafting().what())) return MethodResult.of(true);
        }
        return MethodResult.of(false);
    }

    /** craftItem({name=..., count=64} [, cpuName]) -> jobId; the outcome arrives as a "me_crafting" event. */
    @LuaFunction(mainThread = true)
    public MethodResult craftItem(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        return craft(host, computer, args, Filter.req(args, 0, DEFAULT_ITEM_COUNT), AEItemKey.class);
    }

    /** craftFluid({name=..., count=1000} [, cpuName]) -> jobId; count is in mB. */
    @LuaFunction(mainThread = true)
    public MethodResult craftFluid(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        return craft(host, computer, args, Filter.req(args, 0, DEFAULT_FLUID_COUNT), AEFluidKey.class);
    }

    private MethodResult craft(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args, Filter f,
                               Class<? extends AEKey> type) throws LuaException {
        Config.require(Config.ALLOW_CRAFTING, "Crafting");
        IGrid grid = grid(host);
        if (grid == null) return notConnected(null);
        IGridNode node = node(host);
        ICraftingService cs = grid.getCraftingService();
        AEKey key = findCraftable(cs, f, type);
        if (key == null) return MethodResult.of(null, "NOT_CRAFTABLE");
        if (CraftJobs.pendingFor(computer) >= Config.MAX_PENDING_CRAFTS.get()) {
            return MethodResult.of(null, "TOO_MANY_JOBS");
        }

        ICraftingCPU cpu = null;
        String cpuName = args.optString(1, "");
        if (!cpuName.isEmpty()) {
            cpu = findCpu(cs, cpuName);
            if (cpu == null) return MethodResult.of(null, "CPU_NOT_FOUND");
        }

        IActionSource src = IActionSource.ofMachine(() -> node);
        ICraftingSimulationRequester requester = new ICraftingSimulationRequester() {
            @Override public IActionSource getActionSource() { return src; }
            @Override public IGridNode getGridNode() { return node; }
        };
        var future = cs.beginCraftingCalculation(node.getLevel(), requester, key, f.count,
                CalculationStrategy.REPORT_MISSING_ITEMS);
        return MethodResult.of(CraftJobs.add(future, node, src, cpu, computer, key, f.count));
    }

    @LuaFunction(mainThread = true)
    public MethodResult getCraftingCPUs(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(null);
        ICraftingService cs = grid.getCraftingService();
        List<Object> out = new ArrayList<>();
        int n = 0;
        for (ICraftingCPU cpu : cs.getCpus()) {
            Map<String, Object> m = cpuInfo(cpu, ++n);
            CraftingJobStatus st = cpu.getJobStatus();
            if (st != null) m.put("craftingJob", job(st, cs));
            out.add(m);
        }
        return MethodResult.of(out);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getCraftingTasks(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(null);
        ICraftingService cs = grid.getCraftingService();
        List<Object> out = new ArrayList<>();
        int n = 0;
        for (ICraftingCPU cpu : cs.getCpus()) {
            n++;
            CraftingJobStatus st = cpu.getJobStatus();
            if (st == null) continue;
            Map<String, Object> m = job(st, cs);
            m.put("cpu", cpuInfo(cpu, n));
            out.add(m);
        }
        return MethodResult.of(out);
    }

    /**
     * cancelCraftingTasks(filter): cancels running jobs for the filtered resource, plus this
     * computer's requests that are still calculating. A filter is required; pass {all=true} to
     * cancel every job on the network. Returns how many were cancelled.
     */
    @LuaFunction(mainThread = true)
    public MethodResult cancelCraftingTasks(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_CANCEL, "Cancelling crafting jobs");
        IGrid grid = grid(host);
        if (grid == null) return notConnected(0);
        Filter f = Filter.cancel(args, 0);
        int n = CraftJobs.cancelPending(computer, f::matches);
        for (ICraftingCPU cpu : grid.getCraftingService().getCpus()) {
            CraftingJobStatus st = cpu.getJobStatus();
            if (st != null && f.matches(st.crafting().what())) {
                cpu.cancelJob();
                n++;
            }
        }
        return MethodResult.of(n);
    }

    // ---------------------------------------------------------------- energy

    @LuaFunction(mainThread = true)
    public MethodResult getStoredEnergy(IInWorldGridNodeHost host) throws LuaException {
        IGrid g = grid(host, false);
        return g == null ? notConnected(0) : MethodResult.of(g.getEnergyService().getStoredPower());
    }

    @LuaFunction(mainThread = true)
    public MethodResult getEnergyCapacity(IInWorldGridNodeHost host) throws LuaException {
        IGrid g = grid(host, false);
        return g == null ? notConnected(0) : MethodResult.of(g.getEnergyService().getMaxStoredPower());
    }

    @LuaFunction(mainThread = true)
    public MethodResult getEnergyUsage(IInWorldGridNodeHost host) throws LuaException {
        IGrid g = grid(host, false);
        return g == null ? notConnected(0) : MethodResult.of(g.getEnergyService().getAvgPowerUsage());
    }

    @LuaFunction(mainThread = true)
    public MethodResult getAverageEnergyInput(IInWorldGridNodeHost host) throws LuaException {
        IGrid g = grid(host, false);
        return g == null ? notConnected(0) : MethodResult.of(g.getEnergyService().getAvgPowerInjection());
    }

    @LuaFunction(mainThread = true)
    public MethodResult getEnergyInfo(IInWorldGridNodeHost host) throws LuaException {
        IGrid g = grid(host, false);
        if (g == null) return notConnected(null);
        IEnergyService e = g.getEnergyService();
        Map<String, Object> m = new HashMap<>();
        m.put("stored", e.getStoredPower());
        m.put("capacity", e.getMaxStoredPower());
        m.put("usage", e.getAvgPowerUsage());
        m.put("idleUsage", e.getIdlePowerUsage());
        m.put("input", e.getAvgPowerInjection());
        m.put("powered", e.isNetworkPowered());
        return MethodResult.of(m);
    }

    // ---------------------------------------------------------------- flux accessor

    /**
     * getFluxMode([side]): {mode = "input"|"output"|"both", fast = boolean} of the Applied Flux Flux
     * Accessor this bridge is attached to. Read-only, so it is gated like the energy readouts (the
     * master switch and allowOnCables), not by allowFluxControl. On a cable with several accessors
     * pass the side of the one you mean.
     */
    @LuaFunction(mainThread = true)
    public MethodResult getFluxMode(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        checkAllowed(host);
        Direction side = FluxControl.parseSide(args.optString(0, null));
        FluxControl.Target t = fluxTarget(host, side);
        return t == null ? fluxStatus(null) : MethodResult.of(FluxControl.describe(t));
    }

    /**
     * setFluxMode(mode [, side]): "input", "output" or "both" (any case). Input only accepts FE into
     * the network, output only pushes FE from the network into neighbours. Returns true.
     */
    @LuaFunction(mainThread = true)
    public MethodResult setFluxMode(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_FLUX_CONTROL, "Flux Accessor control");
        checkAllowed(host);
        String text = args.getString(0);
        Direction side = FluxControl.parseSide(args.optString(1, null));
        if (!FluxControl.available()) return fluxStatus(false);
        Object mode = FluxControl.parseMode(text);
        FluxControl.Target t = fluxTarget(host, side);
        if (t == null) return fluxStatus(false);
        t.setMode(mode);
        return MethodResult.of(true);
    }

    /** setFluxFastMode(fast [, side]): Applied Flux's fast mode switch of the accessor. Returns true. */
    @LuaFunction(mainThread = true)
    public MethodResult setFluxFastMode(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_FLUX_CONTROL, "Flux Accessor control");
        checkAllowed(host);
        boolean fast = args.getBoolean(0);
        Direction side = FluxControl.parseSide(args.optString(1, null));
        FluxControl.Target t = fluxTarget(host, side);
        if (t == null) return fluxStatus(false);
        t.setFast(fast);
        return MethodResult.of(true);
    }

    /** The accessor behind the host, or null when Applied Flux is missing or the host is not an accessor. */
    private static FluxControl.Target fluxTarget(IInWorldGridNodeHost host, Direction side) throws LuaException {
        return FluxControl.available() ? FluxControl.find(host, side) : null;
    }

    private static MethodResult fluxStatus(Object value) {
        return MethodResult.of(value, FluxControl.available() ? FluxControl.STATUS_NOT_ACCESSOR : FluxControl.unavailableStatus());
    }

    // ---------------------------------------------------------------- network info

    /** getDrives(): one entry per ME Drive and ME Chest on the grid, with the cells in them. */
    @LuaFunction(mainThread = true)
    public MethodResult getDrives(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = infoGrid(host);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.drivesInfo(grid));
    }

    /** getCells(): the same per-cell entries as getDrives, as one flat list. */
    @LuaFunction(mainThread = true)
    public MethodResult getCells(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = infoGrid(host);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.cellsInfo(grid));
    }

    @LuaFunction(mainThread = true)
    public MethodResult getTotalItemStorage(IInWorldGridNodeHost host) throws LuaException {
        return storageBytes(host, AEKeyType.items(), true);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getUsedItemStorage(IInWorldGridNodeHost host) throws LuaException {
        return storageBytes(host, AEKeyType.items(), false);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getAvailableItemStorage(IInWorldGridNodeHost host) throws LuaException {
        return storageAvailable(host, AEKeyType.items());
    }

    @LuaFunction(mainThread = true)
    public MethodResult getTotalFluidStorage(IInWorldGridNodeHost host) throws LuaException {
        return storageBytes(host, AEKeyType.fluids(), true);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getUsedFluidStorage(IInWorldGridNodeHost host) throws LuaException {
        return storageBytes(host, AEKeyType.fluids(), false);
    }

    @LuaFunction(mainThread = true)
    public MethodResult getAvailableFluidStorage(IInWorldGridNodeHost host) throws LuaException {
        return storageAvailable(host, AEKeyType.fluids());
    }

    /** getStorageInfo(): {items = {total, used, available}, fluids = {...}, other = {[keyTypeId] = {...}}} from one scan. */
    @LuaFunction(mainThread = true)
    public MethodResult getStorageInfo(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = infoGrid(host);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.storageInfo(grid));
    }

    @LuaFunction(mainThread = true)
    public MethodResult getChannelInfo(IInWorldGridNodeHost host) throws LuaException {
        // not requiring an active node: while the network boots the node is inactive, and that is when isBooting matters
        IGrid grid = infoGrid(host, false);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.channelInfo(grid));
    }

    @LuaFunction(mainThread = true)
    public MethodResult getDevices(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = infoGrid(host);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.devices(grid));
    }

    /**
     * getPatterns([filter]): the patterns of every craftable whose key matches the filter (so the
     * filter matches primary outputs), capped. {alternatives = false} leaves possibleInputs out.
     */
    @LuaFunction(mainThread = true)
    public MethodResult getPatterns(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        boolean alternatives = true;
        if (args.count() > 0 && args.get(0) != null && !(args.get(0) instanceof String)) {
            Map<?, ?> t = args.getTable(0);
            if (t.containsKey("input") || t.containsKey("output")) {
                throw new LuaException("getPatterns takes a normal filter (name, tag as \"#c:ingots\", displayName, type, keyType) "
                        + "that is matched against the pattern's primary output; {input = ..., output = ...} is not supported");
            }
            alternatives = !Boolean.FALSE.equals(t.get("alternatives"));
        }
        Filter f = Filter.opt(args, 0, 1);
        IGrid grid = infoGrid(host);
        if (grid == null) return notConnected(null);
        NetworkInfo.Patterns p = NetworkInfo.patterns(grid, f::matches, alternatives);
        return p.truncated() ? MethodResult.of(p.list(), "TRUNCATED") : MethodResult.of(p.list());
    }

    /**
     * getPatternCapacity(): {used, total, free, hosts = {{name, displayName, count, used, total, free}, ...}},
     * the pattern slots of every pattern provider and Assembler Matrix pattern core on the grid.
     */
    @LuaFunction(mainThread = true)
    public MethodResult getPatternCapacity(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = infoGrid(host);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.patternCapacity(grid));
    }

    @LuaFunction(mainThread = true)
    public MethodResult getPendingRequests(IInWorldGridNodeHost host) throws LuaException {
        IGrid grid = infoGrid(host);
        return grid == null ? notConnected(null) : MethodResult.of(NetworkInfo.pendingRequests(grid));
    }

    /** The grid for the network info methods: the config gate first, then the usual connected check. */
    private static IGrid infoGrid(IInWorldGridNodeHost host) throws LuaException {
        return infoGrid(host, true);
    }

    private static IGrid infoGrid(IInWorldGridNodeHost host, boolean requireActive) throws LuaException {
        Config.require(Config.ALLOW_NETWORK_INFO, "Network info");
        return grid(host, requireActive);
    }

    private static MethodResult storageBytes(IInWorldGridNodeHost host, AEKeyType type, boolean total) throws LuaException {
        IGrid grid = infoGrid(host);
        if (grid == null) return notConnected(0);
        long[] bytes = NetworkInfo.storage(grid, type);
        return MethodResult.of(total ? bytes[0] : bytes[1]);
    }

    private static MethodResult storageAvailable(IInWorldGridNodeHost host, AEKeyType type) throws LuaException {
        IGrid grid = infoGrid(host);
        if (grid == null) return notConnected(0);
        long[] bytes = NetworkInfo.storage(grid, type);
        return MethodResult.of(bytes[0] - bytes[1]);
    }

    // ---------------------------------------------------------------- moving stuff

    /** exportItem({name=..., count=64}, "up"|"top"|"north"|...|peripheralName) -> amount moved */
    @LuaFunction(mainThread = true)
    public MethodResult exportItem(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_EXPORT, "Exporting");
        return export(host, computer, Filter.req(args, 0, DEFAULT_ITEM_COUNT), args.getString(1),
                Capabilities.Item.BLOCK, AEItemKey.class, k -> ((AEItemKey) k).toResource());
    }

    @LuaFunction(mainThread = true)
    public MethodResult exportFluid(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_EXPORT, "Exporting");
        return export(host, computer, Filter.req(args, 0, DEFAULT_FLUID_COUNT), args.getString(1),
                Capabilities.Fluid.BLOCK, AEFluidKey.class, k -> ((AEFluidKey) k).toResource());
    }

    /** importItem({name=..., count=64} or {} for anything, direction|peripheralName) -> amount moved */
    @LuaFunction(mainThread = true)
    public MethodResult importItem(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_IMPORT, "Importing");
        return importInto(host, computer, Filter.opt(args, 0, DEFAULT_ITEM_COUNT), args.getString(1),
                Capabilities.Item.BLOCK, r -> AEItemKey.of((ItemResource) r));
    }

    @LuaFunction(mainThread = true)
    public MethodResult importFluid(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_IMPORT, "Importing");
        return importInto(host, computer, Filter.opt(args, 0, DEFAULT_FLUID_COUNT), args.getString(1),
                Capabilities.Fluid.BLOCK, r -> AEFluidKey.of((FluidResource) r));
    }

    /**
     * getCellContents(drive, slot) -> the resources stored in one cell, as getItems entries. Read
     * from the cell itself, so it also answers for a drive that is not powered.
     */
    @LuaFunction(mainThread = true)
    public MethodResult getCellContents(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Object driveId = args.get(0);
        int slot = cellSlot(args, 1);
        IGrid grid = infoGrid(host);
        if (grid == null) return notConnected(null);
        NetworkInfo.DriveLookup found = findDrive(grid, driveId, slot);
        if (found.drive() == null) return MethodResult.of(null, found.status());
        StorageCell cell = found.drive().getOriginalCellInventory(slot - 1);
        if (cell == null) return MethodResult.of(null, "CELL_NOT_FOUND");
        ICraftingService cs = grid.getCraftingService();
        Map<AEKey, String> names = new HashMap<>();
        List<Object> out = new ArrayList<>();
        try {
            for (var e : cell.getAvailableStacks()) {
                if (e.getLongValue() > 0) out.add(stack(e.getKey(), e.getLongValue(), cs, names));
            }
        } catch (RuntimeException e) {
            LOG.debug("Reading the contents of cell slot {} failed", slot, e);
            return MethodResult.of(null, "ERROR: " + (e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName()));
        }
        return MethodResult.of(out);
    }

    /**
     * moveBetweenCells(filter, fromDrive, fromSlot, toDrive, toSlot) -> amount moved. Moves what
     * matches the filter from one cell straight into another, inside the network. With no count in
     * the filter it moves everything that matches and fits. Each resource is extracted from the
     * source cell, inserted into the destination, and any shortfall goes back to the source (or,
     * failing that, into the network) in a finally.
     */
    @LuaFunction(mainThread = true)
    public MethodResult moveBetweenCells(IInWorldGridNodeHost host, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_CELL_MOVE, "Moving between cells");
        Filter f = Filter.req(args, 0, Long.MAX_VALUE);
        Object fromId = args.get(1);
        int fromSlot = cellSlot(args, 2);
        Object toId = args.get(3);
        int toSlot = cellSlot(args, 4);
        IGrid grid = grid(host);
        if (grid == null) return notConnected(0);
        NetworkInfo.DriveLookup from = findDrive(grid, fromId, fromSlot);
        if (from.drive() == null) return MethodResult.of(0, from.status());
        NetworkInfo.DriveLookup to = findDrive(grid, toId, toSlot);
        if (to.drive() == null) return MethodResult.of(0, to.status());
        if (from.drive() == to.drive() && fromSlot == toSlot) throw new LuaException("source and destination are the same cell");
        if (!from.drive().isPowered() || !to.drive().isPowered()) return MethodResult.of(0, "DRIVE_UNPOWERED");
        MEStorage src = from.drive().getCellInventory(fromSlot - 1);
        MEStorage dst = to.drive().getCellInventory(toSlot - 1);
        if (src == null || dst == null) return MethodResult.of(0, "CELL_NOT_FOUND");
        MEStorage network = grid.getStorageService().getInventory();
        IActionSource as = IActionSource.ofMachine(() -> node(host));

        long remaining = f.count;
        long moved = 0;
        try {
            List<AEKey> keys = new ArrayList<>();
            for (var e : src.getAvailableStacks()) {
                if (e.getLongValue() > 0 && f.matches(e.getKey())) keys.add(e.getKey());
            }
            if (keys.isEmpty()) return MethodResult.of(0, "NOT_FOUND");
            boolean anyAvail = false, anyRoom = false;
            for (AEKey key : keys) {
                if (remaining <= 0) break;
                long avail = src.extract(key, remaining, Actionable.SIMULATE, as);
                if (avail <= 0) continue;
                anyAvail = true;
                long fits = dst.insert(key, avail, Actionable.SIMULATE, as);
                if (fits <= 0) continue;
                anyRoom = true;
                long taken = extractOrWarn("moveBetweenCells", src, key, fits, as);
                if (taken <= 0) continue;
                // If the insert throws, the destination may already have kept part of it:
                // measure what it really took, so only the rest goes back to the source.
                long before = amountIn(dst, key);
                long put = 0;
                try {
                    put = dst.insert(key, taken, Actionable.MODULATE, as);
                } catch (RuntimeException e) {
                    long after = amountIn(dst, key);
                    if (before < 0 || after < 0) {
                        // Deliberate: when the destination cannot be read, assume it kept nothing and
                        // hand everything back. That can duplicate, never lose; say so for the admin.
                        LOG.warn("moveBetweenCells: a cell threw and could not be read; up to {} x {} may now exist twice",
                                taken, key.getId());
                    } else {
                        put = Math.max(0, Math.min(taken, after - before));
                    }
                    moved += put; // what did move, so the ERROR return reports it
                    throw e;
                } finally {
                    // runs for any Throwable, so an Error from a cell still hands back or logs
                    long left = taken - put;
                    if (left > 0) handBack(key, left, src, network, as);
                }
                moved += put;
                remaining -= put;
            }
            if (moved == 0) return MethodResult.of(0, !anyAvail ? "NOT_FOUND" : !anyRoom ? "TARGET_FULL" : "NOTHING_MOVED");
        } catch (RuntimeException e) {
            // A broken (add-on) cell: the shortfall of the move it broke was handed back by the
            // finally above; report what did move, with a status, instead of a raw Java error.
            LOG.warn("moveBetweenCells: a cell threw after {} moved", moved, e);
            return MethodResult.of(moved, "ERROR: " + (e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName()));
        }
        return MethodResult.of(moved);
    }

    /**
     * exportToNetwork(filter, target) -> amount moved. Moves what matches the filter out of this
     * network and straight into the storage of another AE2 network, through one of its blocks next
     * to the computer (an ME Interface, say). No buffer in between: the other network stores it at
     * once, by its own priorities. Each resource is extracted here, inserted there, and any
     * shortfall comes back into this network in a finally.
     */
    @LuaFunction(mainThread = true)
    public MethodResult exportToNetwork(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        Config.require(Config.ALLOW_EXPORT, "Exporting");
        Config.require(Config.ALLOW_NETWORK_TRANSFER, "Moving to another network");
        Filter f = Filter.req(args, 0, DEFAULT_ITEM_COUNT);
        String target = args.getString(1);
        IGrid grid = grid(host);
        if (grid == null) return notConnected(0);
        IInWorldGridNodeHost other = resolveGridHost(host, computer, target);
        if (other == null) return MethodResult.of(0, "NETWORK_NOT_FOUND");
        // the same rule as for the bridge itself: with allowOnCables off, only full AE2 blocks
        if (other instanceof IPartHost && !Config.ALLOW_ON_CABLES.get()) return MethodResult.of(0, "TARGET_NOT_ALLOWED");
        IGridNode otherNode = node(other);
        IGrid otherGrid;
        try {
            otherGrid = otherNode != null && otherNode.hasGridBooted() && otherNode.isActive() ? otherNode.getGrid() : null;
        } catch (IllegalStateException destroyed) {
            otherGrid = null;
        }
        if (otherGrid == null) return MethodResult.of(0, "TARGET_NOT_CONNECTED");
        if (otherGrid == grid) return MethodResult.of(0, "SAME_NETWORK");

        MEStorage here = grid.getStorageService().getInventory();
        MEStorage there = otherGrid.getStorageService().getInventory();
        IActionSource as = IActionSource.ofMachine(() -> node(host));
        IActionSource otherAs = IActionSource.ofMachine(() -> node(other));

        long remaining = f.count;
        long moved = 0;
        try {
            List<AEKey> keys = new ArrayList<>();
            for (var e : grid.getStorageService().getCachedInventory()) {
                if (e.getLongValue() > 0 && f.matches(e.getKey())) keys.add(e.getKey());
            }
            if (keys.isEmpty()) return MethodResult.of(0, "NOT_FOUND");
            boolean anyAvail = false, anyRoom = false;
            for (AEKey key : keys) {
                if (remaining <= 0) break;
                long avail = here.extract(key, remaining, Actionable.SIMULATE, as);
                if (avail <= 0) continue;
                anyAvail = true;
                long fits = there.insert(key, avail, Actionable.SIMULATE, otherAs);
                if (fits <= 0) continue;
                anyRoom = true;
                long taken = extractOrWarn("exportToNetwork", here, key, fits, as);
                if (taken <= 0) continue;
                // If the insert throws, the other network may already have kept part of it:
                // measure what it really took, so only the rest comes back.
                long before = extractable(there, key, otherAs);
                long put = 0;
                boolean done = false, measured = false;
                try {
                    put = there.insert(key, taken, Actionable.MODULATE, otherAs);
                    done = true;
                } catch (RuntimeException e) {
                    long after = extractable(there, key, otherAs);
                    if (before >= 0 && after >= 0) {
                        put = Math.max(0, Math.min(taken, after - before));
                        measured = true;
                    }
                    moved += put;
                    throw e;
                } finally {
                    if (!done && !measured) {
                        // could not tell what the other network kept: hand all of it back,
                        // which can duplicate but never lose
                        LOG.warn("exportToNetwork: the other network threw; up to {} x {} may now exist twice", taken, key.getId());
                    }
                    long left = taken - put;
                    if (left > 0) {
                        long back = 0;
                        try {
                            back = here.insert(key, left, Actionable.MODULATE, as);
                        } catch (RuntimeException e) {
                            LOG.warn("exportToNetwork: returning {} x {} failed", left, key.getId(), e);
                        }
                        if (back < left) LOG.warn("exportToNetwork: {} x {} could not be returned and was lost", left - back, key.getId());
                    }
                }
                moved += put;
                remaining -= put;
            }
            if (moved == 0) return MethodResult.of(0, !anyAvail ? "NOT_FOUND" : !anyRoom ? "TARGET_FULL" : "NOTHING_MOVED");
        } catch (RuntimeException e) {
            LOG.warn("exportToNetwork: storage threw after {} moved", moved, e);
            return MethodResult.of(moved, "ERROR: " + (e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName()));
        }
        return MethodResult.of(moved);
    }

    /** The AE2 block named by target: a direction from this block, or a peripheral the computer sees. */
    private static IInWorldGridNodeHost resolveGridHost(IInWorldGridNodeHost host, IComputerAccess computer, String target) {
        String t = target.toLowerCase(Locale.ROOT);
        Direction dir = switch (t) {
            case "top" -> Direction.UP;
            case "bottom" -> Direction.DOWN;
            default -> Direction.byName(t);
        };
        BlockEntity found = null;
        if (dir != null && host instanceof BlockEntity be && be.getLevel() != null) {
            found = be.getLevel().getBlockEntity(be.getBlockPos().relative(dir));
        } else {
            IPeripheral p = computer.getAvailablePeripheral(target);
            if (p != null && p.getTarget() instanceof BlockEntity be) found = be;
        }
        return found instanceof IInWorldGridNodeHost h ? h : null;
    }

    /** A MODULATE extract that, if it throws, logs what may have gone before rethrowing. */
    private static long extractOrWarn(String what, MEStorage from, AEKey key, long amount, IActionSource as) {
        try {
            return from.extract(key, amount, Actionable.MODULATE, as);
        } catch (RuntimeException e) {
            LOG.warn("{}: taking {} x {} threw; part of it may be lost", what, amount, key.getId());
            throw e;
        }
    }

    /** How much of key a whole network would give up, or -1 if it cannot be read. */
    private static long extractable(MEStorage storage, AEKey key, IActionSource as) {
        try {
            return storage.extract(key, Long.MAX_VALUE, Actionable.SIMULATE, as);
        } catch (RuntimeException e) {
            return -1;
        }
    }

    /** How much of key the storage holds, or -1 if it cannot be read. */
    private static long amountIn(MEStorage storage, AEKey key) {
        try {
            return storage.getAvailableStacks().get(key);
        } catch (RuntimeException e) {
            return -1;
        }
    }

    /** Returns amount of key to the source cell, then to the network; logs whatever neither takes. */
    private static void handBack(AEKey key, long amount, MEStorage src, MEStorage network, IActionSource as) {
        long back = 0;
        try {
            back = src.insert(key, amount, Actionable.MODULATE, as);
        } catch (RuntimeException e) {
            LOG.warn("moveBetweenCells: returning {} x {} to the source cell failed", amount, key.getId(), e);
        }
        if (back < amount) {
            try {
                back += network.insert(key, amount - back, Actionable.MODULATE, as);
            } catch (RuntimeException e) {
                LOG.warn("moveBetweenCells: returning {} x {} to the network failed", amount - back, key.getId(), e);
            }
        }
        if (back < amount) LOG.warn("moveBetweenCells: {} x {} could not be returned and was lost", amount - back, key.getId());
    }

    /** findDrive plus the slot range check shared by the cell methods (slot 0 means the whole drive). */
    private static NetworkInfo.DriveLookup findDrive(IGrid grid, Object driveId, int slot) throws LuaException {
        NetworkInfo.DriveLookup found = NetworkInfo.findDrive(grid, driveId);
        if (found.drive() != null && slot > found.drive().getCellCount()) {
            throw new LuaException("slot must be between 1 and " + found.drive().getCellCount() + " for this drive");
        }
        return found;
    }

    /**
     * importItemToDrive(filter, source, drive) -> amount moved. Like importItem, but everything goes
     * into the cells of one drive or ME chest instead of wherever the network's priorities send it.
     * drive is a position {x, y, z} as getDrives returns it, or the drive's custom name.
     */
    @LuaFunction(mainThread = true)
    public MethodResult importItemToDrive(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        requireDirectImport();
        return importDirect(host, computer, Filter.opt(args, 0, DEFAULT_ITEM_COUNT), args.getString(1), args.get(2), 0,
                Capabilities.Item.BLOCK, r -> AEItemKey.of((ItemResource) r));
    }

    @LuaFunction(mainThread = true)
    public MethodResult importFluidToDrive(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        requireDirectImport();
        return importDirect(host, computer, Filter.opt(args, 0, DEFAULT_FLUID_COUNT), args.getString(1), args.get(2), 0,
                Capabilities.Fluid.BLOCK, r -> AEFluidKey.of((FluidResource) r));
    }

    /** importItemToCell(filter, source, drive, slot) -> amount moved, into the one cell in that slot (1-based, as getCells gives it). */
    @LuaFunction(mainThread = true)
    public MethodResult importItemToCell(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        requireDirectImport();
        return importDirect(host, computer, Filter.opt(args, 0, DEFAULT_ITEM_COUNT), args.getString(1), args.get(2), cellSlot(args, 3),
                Capabilities.Item.BLOCK, r -> AEItemKey.of((ItemResource) r));
    }

    @LuaFunction(mainThread = true)
    public MethodResult importFluidToCell(IInWorldGridNodeHost host, IComputerAccess computer, IArguments args) throws LuaException {
        requireDirectImport();
        return importDirect(host, computer, Filter.opt(args, 0, DEFAULT_FLUID_COUNT), args.getString(1), args.get(2), cellSlot(args, 3),
                Capabilities.Fluid.BLOCK, r -> AEFluidKey.of((FluidResource) r));
    }

    private static void requireDirectImport() throws LuaException {
        Config.require(Config.ALLOW_IMPORT, "Importing");
        Config.require(Config.ALLOW_DIRECT_IMPORT, "Importing into a chosen drive or cell");
    }

    /** The 1-based slot argument of the ToCell methods; checked against the drive's slot count later. */
    private static int cellSlot(IArguments args, int i) throws LuaException {
        int slot = args.getInt(i);
        if (slot < 1) throw new LuaException("slot must be 1 or more");
        return slot;
    }

    /*
     * Never call into ME storage while one of our NeoForge transactions is open: AE2's storage bus
     * opens its own root transaction and NeoForge forbids two roots on one thread. So each side is
     * moved in its own step, and any shortfall is handed back to where it came from.
     */

    private <R extends Resource> MethodResult export(IInWorldGridNodeHost host, IComputerAccess computer, Filter f,
                                                     String target, BlockCapability<ResourceHandler<R>, Direction> cap,
                                                     Class<? extends AEKey> keyType, Function<AEKey, R> toResource) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(0);
        ResourceHandler<R> handler = resolve(host, computer, target, cap);
        if (handler == null) return MethodResult.of(0, "INVENTORY_NOT_FOUND");
        MEStorage storage = grid.getStorageService().getInventory();
        IActionSource src = IActionSource.ofMachine(() -> node(host));

        AEKey key = null;
        for (var e : grid.getStorageService().getCachedInventory()) {
            if (keyType.isInstance(e.getKey()) && e.getLongValue() > 0 && f.matches(e.getKey())) {
                key = e.getKey();
                break;
            }
        }
        if (key == null) return MethodResult.of(0, "NOT_FOUND");

        R res = toResource.apply(key);
        long avail = storage.extract(key, f.count, Actionable.SIMULATE, src);
        int want = (int) Math.min(avail, Integer.MAX_VALUE);
        if (want <= 0) return MethodResult.of(0);

        int accepted;
        try (Transaction tx = Transaction.openRoot()) {
            accepted = handler.insert(res, want, tx); // never committed: a simulation
        }
        if (accepted <= 0) return MethodResult.of(0, "TARGET_FULL");

        long taken = storage.extract(key, accepted, Actionable.MODULATE, src);
        int inserted = 0;
        try {
            try (Transaction tx = Transaction.openRoot()) {
                inserted = handler.insert(res, (int) taken, tx);
                tx.commit();
            }
        } finally {
            long left = taken - inserted;
            if (left > 0) {
                long back = storage.insert(key, left, Actionable.MODULATE, src);
                if (back < left) LOG.warn("exportItem: {} x {} could not be returned to the ME network and was lost", left - back, key.getId());
            }
        }
        return MethodResult.of(inserted);
    }

    private <R extends Resource> MethodResult importInto(IInWorldGridNodeHost host, IComputerAccess computer, Filter f,
                                                         String target, BlockCapability<ResourceHandler<R>, Direction> cap,
                                                         Function<R, AEKey> toKey) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(0);
        ResourceHandler<R> handler = resolve(host, computer, target, cap);
        if (handler == null) return MethodResult.of(0, "INVENTORY_NOT_FOUND");
        IActionSource src = IActionSource.ofMachine(() -> node(host));
        return MethodResult.of(moveIn(handler, grid.getStorageService().getInventory(), src, f, toKey, "importItem"));
    }

    /**
     * The ToDrive and ToCell imports: the same move as importInto, but into the cells of one drive
     * (slot 0) or into the single cell in a 1-based slot. Goes through the drive's own cell handlers
     * (IChestOrDrive.getCellInventory), which apply each cell's partition and keep the drive's state
     * and the network's view of its contents up to date.
     */
    private <R extends Resource> MethodResult importDirect(IInWorldGridNodeHost host, IComputerAccess computer, Filter f,
                                                           String target, Object driveId, int slot,
                                                           BlockCapability<ResourceHandler<R>, Direction> cap,
                                                           Function<R, AEKey> toKey) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(0);
        ResourceHandler<R> handler = resolve(host, computer, target, cap);
        if (handler == null) return MethodResult.of(0, "INVENTORY_NOT_FOUND");
        NetworkInfo.DriveLookup found = findDrive(grid, driveId, slot);
        if (found.drive() == null) return MethodResult.of(0, found.status());
        IChestOrDrive drive = found.drive();
        if (!drive.isPowered()) return MethodResult.of(0, "DRIVE_UNPOWERED");
        MEStorage dest;
        if (slot > 0) {
            dest = drive.getCellInventory(slot - 1);
            if (dest == null) return MethodResult.of(0, "CELL_NOT_FOUND");
        } else {
            dest = new DriveCells(drive);
            if (!((DriveCells) dest).hasCells()) return MethodResult.of(0, "CELL_NOT_FOUND");
        }
        IActionSource src = IActionSource.ofMachine(() -> node(host));
        return MethodResult.of(moveIn(handler, dest, src, f, toKey, slot > 0 ? "importToCell" : "importToDrive"));
    }

    /**
     * All the cells of one drive as one insert-only storage. A resource goes first into the cells
     * that already hold it, then into the others, each in slot order, which is how AE2 fills
     * cells of equal priority. Extract is never used (moveIn hands shortfalls back to the source).
     */
    private static final class DriveCells implements MEStorage {
        private final IChestOrDrive drive;

        DriveCells(IChestOrDrive drive) {
            this.drive = drive;
        }

        boolean hasCells() {
            for (int i = 0; i < drive.getCellCount(); i++) {
                if (drive.getCellInventory(i) != null) return true;
            }
            return false;
        }

        @Override
        public long insert(AEKey what, long amount, Actionable mode, IActionSource source) {
            int n = drive.getCellCount();
            MEStorage[] cells = new MEStorage[n];
            boolean[] holds = new boolean[n];
            for (int i = 0; i < n; i++) {
                cells[i] = drive.getCellInventory(i);
                holds[i] = cells[i] != null && cells[i].extract(what, 1, Actionable.SIMULATE, source) > 0;
            }
            long done = 0;
            for (int pass = 0; pass < 2; pass++) {
                for (int i = 0; i < n && done < amount; i++) {
                    if (cells[i] == null || holds[i] != (pass == 0)) continue;
                    try {
                        done += cells[i].insert(what, amount - done, mode, source);
                    } catch (RuntimeException e) {
                        // The cells before this one may already hold part of the amount, so a throw
                        // must not escape: moveIn would then hand the whole amount back to the
                        // source and duplicate what those cells took. Stop and report what was stored.
                        LOG.warn("importToDrive: cell in slot {} threw while taking {} x {}; stopping with {} stored",
                                i + 1, amount - done, what.getId(), done, e);
                        return done;
                    }
                }
            }
            return done;
        }

        @Override
        public Component getDescription() {
            return Component.literal("drive");
        }
    }

    /**
     * Moves what matches f out of handler into storage, slot by slot, and returns how much was
     * stored. Each side moves in its own step (see above); whatever storage does not take goes back
     * to the source.
     */
    private static <R extends Resource> long moveIn(ResourceHandler<R> handler, MEStorage storage, IActionSource src,
                                                    Filter f, Function<R, AEKey> toKey, String what) {
        long remaining = f.count;
        long moved = 0;
        for (int slot = 0; slot < handler.size() && remaining > 0; slot++) {
            R res = handler.getResource(slot);
            if (res == null || res.isEmpty()) continue;
            AEKey key = toKey.apply(res);
            if (key == null || !f.matches(key)) continue;
            long amount = Math.min(handler.getAmountAsLong(slot), remaining);
            long fits = storage.insert(key, amount, Actionable.SIMULATE, src);
            if (fits <= 0) continue;

            int extracted;
            try (Transaction tx = Transaction.openRoot()) {
                extracted = handler.extract(slot, res, (int) Math.min(fits, Integer.MAX_VALUE), tx);
                tx.commit();
            }
            if (extracted <= 0) continue;

            long stored = 0;
            try {
                stored = storage.insert(key, extracted, Actionable.MODULATE, src);
            } finally {
                // whatever ME did not take (including everything, if the insert threw) goes back to the source
                long left = extracted - stored;
                if (left > 0) {
                    int back = 0;
                    try (Transaction tx = Transaction.openRoot()) {
                        back = handler.insert(slot, res, (int) left, tx);
                        if (back < left) back += handler.insert(res, (int) (left - back), tx);
                        tx.commit();
                    } catch (RuntimeException e) {
                        LOG.warn("{}: returning {} x {} to the source inventory failed", what, left, key.getId(), e);
                    }
                    if (back < left) LOG.warn("{}: {} x {} could not be returned to the source inventory and was lost", what, left - back, key.getId());
                }
            }
            moved += stored;
            remaining -= stored;
            if (stored < extracted) break; // ME is full for this resource
        }
        return moved;
    }

    /**
     * Target is a direction relative to the AE block ("up"/"top", "down"/"bottom", "north", ...)
     * or the name of a peripheral the computer can see (a side like "left" or a wired name).
     */
    @SuppressWarnings("unchecked")
    private static <R extends Resource> ResourceHandler<R> resolve(IInWorldGridNodeHost host, IComputerAccess computer,
                                                                   String target, BlockCapability<ResourceHandler<R>, Direction> cap) {
        String t = target.toLowerCase(Locale.ROOT);
        Direction dir = switch (t) {
            case "top" -> Direction.UP;
            case "bottom" -> Direction.DOWN;
            default -> Direction.byName(t);
        };
        if (dir != null && host instanceof BlockEntity be && be.getLevel() != null) {
            return be.getLevel().getCapability(cap, be.getBlockPos().relative(dir), dir.getOpposite());
        }
        IPeripheral p = computer.getAvailablePeripheral(target);
        if (p == null) return null;
        Object obj = p.getTarget();
        if (obj instanceof BlockEntity be && be.getLevel() != null) {
            return be.getLevel().getCapability(cap, be.getBlockPos(), null);
        }
        if (obj instanceof ResourceHandler<?> rh) return (ResourceHandler<R>) rh;
        return null;
    }

    // ---------------------------------------------------------------- helpers

    private static IGridNode node(IInWorldGridNodeHost host) {
        IGridNode n = host.getGridNode(null);
        if (n != null) return n;
        for (Direction d : Direction.values()) {
            n = host.getGridNode(d);
            if (n != null) return n;
        }
        return null;
    }

    /** The grid if the bridge may use it right now; null if not connected. Throws when the server disabled it. */
    private static IGrid grid(IInWorldGridNodeHost host) throws LuaException {
        return grid(host, true);
    }

    /** requireActive=false is for read-only energy readouts, which matter most when the network is unpowered. */
    private static IGrid grid(IInWorldGridNodeHost host, boolean requireActive) throws LuaException {
        checkAllowed(host);
        IGridNode n = node(host);
        if (n == null || !n.hasGridBooted() || (requireActive && !n.isActive())) return null;
        try {
            return n.getGrid();
        } catch (IllegalStateException destroyed) {
            return null;
        }
    }

    private static void checkAllowed(IInWorldGridNodeHost host) throws LuaException {
        if (!Config.ENABLED.get()) throw new LuaException("Applied ComputerCraft is disabled on this server");
        if (host instanceof IPartHost && !Config.ALLOW_ON_CABLES.get()) {
            throw new LuaException("The ME bridge only works on full AE2 blocks on this server, not cables");
        }
    }

    private static MethodResult notConnected(Object value) {
        return MethodResult.of(value, "NOT_CONNECTED");
    }

    private MethodResult list(IInWorldGridNodeHost host, Predicate<AEKey> keep) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(null);
        ICraftingService cs = grid.getCraftingService();
        List<Object> out = new ArrayList<>();
        for (var e : grid.getStorageService().getCachedInventory()) {
            if (e.getLongValue() > 0 && keep.test(e.getKey())) out.add(stack(e.getKey(), e.getLongValue(), cs));
        }
        return MethodResult.of(out);
    }

    private MethodResult one(IInWorldGridNodeHost host, Filter f, Class<? extends AEKey> type) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(null);
        ICraftingService cs = grid.getCraftingService();
        for (var e : grid.getStorageService().getCachedInventory()) {
            if (type.isInstance(e.getKey()) && f.matches(e.getKey())) return MethodResult.of(stack(e.getKey(), e.getLongValue(), cs));
        }
        AEKey craftable = findCraftable(cs, f, type);
        if (craftable != null) return MethodResult.of(stack(craftable, 0, cs));
        return MethodResult.of(null, "NOT_FOUND");
    }

    private MethodResult craftables(IInWorldGridNodeHost host, AEKeyFilter type, Filter f) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(null);
        ICraftingService cs = grid.getCraftingService();
        var cached = grid.getStorageService().getCachedInventory();
        List<Object> out = new ArrayList<>();
        for (AEKey k : cs.getCraftables(type)) {
            if (f.matches(k)) out.add(stack(k, cached.get(k), cs));
        }
        return MethodResult.of(out);
    }

    private MethodResult craftableCheck(IInWorldGridNodeHost host, IArguments args, Class<? extends AEKey> type) throws LuaException {
        IGrid grid = grid(host);
        if (grid == null) return notConnected(false);
        return MethodResult.of(findCraftable(grid.getCraftingService(), Filter.req(args, 0, 1), type) != null);
    }

    private static AEKey findCraftable(ICraftingService cs, Filter f, Class<? extends AEKey> type) {
        for (AEKey k : cs.getCraftables(type::isInstance)) {
            if (f.matches(k)) return k;
        }
        return null;
    }

    /** The CPU's own name, or "CPU #n" (n = 1-based position in getCpus()) when unnamed, like AE2's screen. */
    private static String cpuLabel(ICraftingCPU cpu, int position) {
        return cpu.getName() != null ? cpu.getName().getString() : "CPU #" + position;
    }

    /**
     * Finds a CPU by the name it was given in AE2, else by the "CPU #n" label of an unnamed CPU
     * (n = 1-based position in getCpus()), else, for 0.1.0 compatibility, "Unnamed" for the first
     * unnamed CPU. A CPU literally named "CPU #3" wins over the unnamed CPU in position 3.
     */
    private static ICraftingCPU findCpu(ICraftingService cs, String wanted) {
        for (ICraftingCPU c : cs.getCpus()) {
            if (c.getName() != null && wanted.equals(c.getName().getString())) return c;
        }
        int n = 0;
        for (ICraftingCPU c : cs.getCpus()) {
            n++;
            if (c.getName() != null) continue;
            if (wanted.equals(cpuLabel(c, n)) || wanted.equals("Unnamed")) return c;
        }
        return null;
    }

    private static Map<String, Object> cpuInfo(ICraftingCPU cpu, int position) {
        Map<String, Object> m = new HashMap<>();
        m.put("name", cpuLabel(cpu, position));
        m.put("storage", cpu.getAvailableStorage());
        m.put("coProcessors", cpu.getCoProcessors());
        m.put("isBusy", cpu.isBusy());
        m.put("selectionMode", String.valueOf(cpu.getSelectionMode()));
        return m;
    }

    static Map<String, Object> stack(AEKey key, long amount, ICraftingService cs) {
        return stack(key, amount, cs, null);
    }

    /** names, when given, memoizes display names for the duration of one call. */
    static Map<String, Object> stack(AEKey key, long amount, ICraftingService cs, Map<AEKey, String> names) {
        Map<String, Object> m = new HashMap<>();
        m.put("name", key.getId().toString());
        m.put("displayName", names == null ? key.getDisplayName().getString()
                : names.computeIfAbsent(key, k -> k.getDisplayName().getString()));
        m.put("count", amount);
        m.put("amount", amount);
        m.put("isCraftable", cs != null && cs.isCraftable(key));
        String keyType = key.getType().getId().toString();
        m.put("type", key instanceof AEFluidKey ? "fluid" : key instanceof AEItemKey ? "item" : keyType);
        m.put("keyType", keyType);
        String unit = key.getUnitSymbol();
        if (unit != null) m.put("unit", unit);
        m.put("amountPerUnit", key.getAmountPerUnit());
        if (key instanceof AEItemKey ik) {
            m.put("maxStackSize", ik.getMaxStackSize());
            m.put("hasComponents", ik.hasComponents());
        }
        return m;
    }

    private static Map<String, Object> job(CraftingJobStatus st, ICraftingService cs) {
        Map<String, Object> m = new HashMap<>();
        m.put("resource", stack(st.crafting().what(), st.crafting().amount(), cs));
        m.put("quantity", st.crafting().amount());
        m.put("totalItems", st.totalItems());
        m.put("progress", st.progress());
        m.put("completion", st.totalItems() > 0 ? st.progress() / (double) st.totalItems() : 0.0);
        return m;
    }

    /**
     * Lua filter: a string id, or a table with any of
     *   name = "minecraft:iron_ingot"   exact id
     *   name = "#c:ingots"              tag (item or fluid tag, by key type)
     *   displayName = "iron"            case-insensitive substring
     *   keyType = "appflux:flux"        exact AE2 key type id (see the keyType field of getResources)
     *   type = "item" | "fluid" | an AE2 key type id   same idea, with the short names for items and fluids
     * keyType and type only narrow a search. Methods that move, craft or cancel need a name, tag or
     * displayName as well; only getResources and getResource accept a keyType or type on its own.
     *   count / amount = 64             how many to move or craft
     * Components are not matched: a name matches every variant of that id.
     */
    private static final class Filter {
        final String name;
        final Identifier tag;
        final String displayName;
        final String keyType;
        final String type;
        final boolean all;
        final long count;

        private Filter(String name, String displayName, String keyType, String type, boolean all, long count) throws LuaException {
            if (name != null && name.startsWith("#")) {
                Identifier id = name.length() > 1 ? Identifier.tryParse(name.substring(1)) : null;
                if (id == null) throw new LuaException("bad tag: " + name);
                this.tag = id;
                this.name = null;
            } else {
                this.tag = null;
                this.name = name;
            }
            this.displayName = displayName;
            this.keyType = keyType;
            this.type = type;
            this.all = all;
            this.count = count;
        }

        static Filter req(IArguments args, int i, long defCount) throws LuaException {
            Filter f = opt(args, i, defCount);
            if (f.isEmpty()) {
                throw new LuaException("filter needs a name, tag or displayName, e.g. {name=\"minecraft:iron_ingot\"}");
            }
            return f;
        }

        /** getResource: like req, but a keyType or type alone is enough (it returns the first match). */
        static Filter reqResource(IArguments args, int i, long defCount) throws LuaException {
            Filter f = opt(args, i, defCount);
            if (f.isEmpty() && f.keyType == null && f.type == null) {
                throw new LuaException("filter needs a name, tag, displayName, keyType or type, e.g. {keyType=\"appflux:flux\"}");
            }
            return f;
        }

        /** Cancel needs a real filter or an explicit {all=true}, so a nil argument can't wipe every job. */
        static Filter cancel(IArguments args, int i) throws LuaException {
            Filter f = opt(args, i, 1);
            if (f.isEmpty() && !f.all) throw new LuaException("pass a filter with a name, tag or displayName, or {all=true} to cancel every job on the network");
            return f;
        }

        static Filter opt(IArguments args, int i, long defCount) throws LuaException {
            if (args.count() <= i || args.get(i) == null) return new Filter(null, null, null, null, false, defCount);
            Object raw = args.get(i);
            if (raw instanceof String s) return new Filter(s, null, null, null, false, defCount);
            Map<?, ?> t = args.getTable(i);
            String name = t.get("name") instanceof String s ? s : null;
            String dn = t.get("displayName") instanceof String s ? s.toLowerCase(Locale.ROOT) : null;
            String keyType = t.get("keyType") instanceof String s ? s : null;
            String type = t.get("type") instanceof String s ? s : null;
            boolean all = Boolean.TRUE.equals(t.get("all"));
            long count = t.get("count") instanceof Number n ? n.longValue()
                    : t.get("amount") instanceof Number n2 ? n2.longValue() : defCount;
            if (count < 1) throw new LuaException("count must be >= 1");
            return new Filter(name, dn, keyType, type, all, count);
        }

        boolean isEmpty() {
            return name == null && tag == null && displayName == null;
        }

        private boolean matchesType(AEKey k) {
            return switch (type) {
                case "item" -> k instanceof AEItemKey;
                case "fluid" -> k instanceof AEFluidKey;
                default -> type.equals(k.getType().getId().toString());
            };
        }

        boolean matches(AEKey k) {
            if (name != null && !name.equals(k.getId().toString())) return false;
            if (keyType != null && !keyType.equals(k.getType().getId().toString())) return false;
            if (type != null && !matchesType(k)) return false;
            if (tag != null) {
                boolean tagged = k instanceof AEItemKey ? k.isTagged(TagKey.create(Registries.ITEM, tag))
                        : k instanceof AEFluidKey && k.isTagged(TagKey.create(Registries.FLUID, tag));
                if (!tagged) return false;
            }
            return displayName == null || k.getDisplayName().getString().toLowerCase(Locale.ROOT).contains(displayName);
        }
    }
}
